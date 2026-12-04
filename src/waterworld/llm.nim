## Claude-backed skimmer orders. A policy is just a prompt: the game server
## composes the seat's sensor frame plus that seat's PLAYER_PROMPT and asks
## Claude what its skimmer goes for over the next 3.0 seconds.
##
## Inherited from `coworld-ctf/src/ctf/llm.nim` behaviour for behaviour — the
## credential ladder, the single-haiku model list, the `throttled` fast-fail, the
## fence-tolerant JSON extraction and the rune-boundary truncation are all that
## file's, because they are all scar tissue from real hosted failures.
##
## Waterworld is a SIMULTANEOUS-decision game, so all four seats' calls go out
## as ONE parallel batch per turn (`curly.makeRequests`). Seats are never
## queried sequentially: that is what keeps 24 turns inside the wall-clock
## budget.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT (hosted), or local Bedrock bearer token
##   ANTHROPIC_API_KEY
##   ANTHROPIC_API_KEY_URI
## With none of them the client disables itself and every turn falls back to the
## scripted layer INSTANTLY, with no network wait — which is what lets offline
## certification finish in seconds.

import std/[json, os, strutils]

import bitworld/runtime
import curly

import sim_types, intents, prompts

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"

type
  LlmTransport* = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmClient* = ref object
    curl*: Curly
    transport*: LlmTransport
    apiKey: string
    sidecarEndpoint: string
    bedrockEndpoint: string
    bedrockModels: seq[string]
    bedrockModel: int
    bedrockToken: string
    model*: string
    maxOutputTokens*: int
    disabled*: bool
    throttled*: bool
      ## The provider answered 429 and there is no other candidate model to
      ## rotate to. Set per turn, cleared by the turn loop: retrying inside the
      ## same turn cannot succeed, so the seat fails fast to the scripted
      ## fallback instead of spending the turn budget on a call that will be
      ## refused again.

  LlmError* = object of ValueError
    kind*: string          ## "episode_inconclusive" or "player_error"
    cause*: string
    httpStatus*: int

proc newLlmError(msg, kind, cause: string, httpStatus = 0): ref LlmError =
  result = newException(LlmError, msg)
  result.kind = kind
  result.cause = cause
  result.httpStatus = httpStatus

proc resolveApiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY").strip()
  if result.len > 0:
    return
  let uri = getEnv("ANTHROPIC_API_KEY_URI").strip()
  if uri.len == 0:
    return ""
  try:
    result = readCogameUri(uri, "ANTHROPIC_API_KEY_URI").strip()
  except CatchableError as error:
    echo "waterworld llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

proc bedrockModelIds(): seq[string] =
  ## Bedrock inference-profile candidates, tried in order; BEDROCK_MODEL pins
  ## one. There is exactly ONE candidate — haiku — because every sonnet
  ## inference profile times out on every sidecar call (cogame-raid round 2,
  ## 2026-08-23), and one haiku throttle then cascades into a whole episode of
  ## scripted fallbacks because the retry burns the turn. With no second
  ## candidate a throttle fails fast (see `throttled`) and the seat plays the
  ## scripted fallback for that turn only.
  let pinned = getEnv("BEDROCK_MODEL").strip()
  if pinned.len > 0:
    return @[pinned]
  @["us.anthropic.claude-haiku-4-5-20251001-v1:0"]

proc tryNextBedrockModel(client: LlmClient, why: string): bool =
  if client.transport != ltBedrock or
      client.bedrockModel + 1 >= client.bedrockModels.len:
    return false
  client.bedrockModel.inc
  echo "waterworld llm: ", client.bedrockModels[client.bedrockModel - 1],
    " unusable (", why, "); falling back to ",
    client.bedrockModels[client.bedrockModel]
  true

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" &
    client.bedrockModels[client.bedrockModel] & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: (if config.model.len > 0: config.model
            else: "claude-haiku-4-5-20251001"),
    maxOutputTokens: max(1, config.maxOutputTokens)
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    let envModel = getEnv("COWORLD_LLM_MODEL").strip()
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    result.model =
      if config.model.len > 0: config.model
      elif envModel.len > 0: envModel
      else: "anthropic/claude-haiku-5.5"
    result.curl = newCurly()
    return
  let
    bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
    bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION", getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.bedrockModels = bedrockModelIds()
    result.bedrockToken = bedrockToken
    result.curl = newCurly()
    echo "waterworld llm: bedrock transport, model ",
      result.bedrockModels[result.bedrockModel]
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    result.curl = newCurly()
    echo "waterworld llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    result.disabled = true
    ## The exact phrase phase 60 greps the GAME log for, alongside "falling
    ## back" in decide.nim: "LLM provider is unavailable".
    echo "waterworld llm: no credentials — the LLM provider is unavailable; ",
      "every turn is falling back to the scripted layer"

proc requestFor*(
  client: LlmClient, system, user: string, slot: int, modelOverride = ""
): tuple[url: string, headers: HttpHeaders, body: string] =
  ## One Messages-API request, shaped for whichever transport is live.
  let chosenModel =
    if modelOverride.strip().len > 0: modelOverride.strip()
    else: client.model
  var body = %*{
    "max_tokens": client.maxOutputTokens,
    "system": system,
    "messages": [{"role": "user", "content": user}]
  }
  var headers: HttpHeaders
  if client.transport == ltSidecar and slot >= 0:
    headers["X-Coworld-Player-Slot"] = $slot
  headers["content-type"] = "application/json"
  if client.transport == ltBedrock:
    body["anthropic_version"] = %BedrockAnthropicVersion
    if client.bedrockToken.len > 0:
      headers["authorization"] = "Bearer " & client.bedrockToken
    result.url =
      if modelOverride.strip().len > 0:
        client.bedrockEndpoint & "/model/" & modelOverride.strip() & "/invoke"
      else:
        client.bedrockUrl()
  elif client.transport == ltSidecar:
    body["model"] = %chosenModel
    if chosenModel == "anthropic/claude-haiku-5.5":
      body["thinking"] = %*{"type": "disabled"}
    headers["anthropic-version"] = AnthropicVersion
    result.url = client.sidecarEndpoint & "/v1/messages"
  else:
    body["model"] = %chosenModel
    ## Only the Claude 5 / Opus tiers accept an effort setting; Haiku 4.5
    ## rejects the whole request with a 400 if it is present.
    if "haiku" notin chosenModel and "4-5" notin chosenModel:
      body["output_config"] = %*{"effort": "low"}
    headers["x-api-key"] = client.apiKey
    headers["anthropic-version"] = AnthropicVersion
    result.url = AnthropicUrl
  result.headers = headers
  result.body = $body

proc textOf*(
  client: LlmClient, response: Response, error, url: string
): string =
  ## The text of one batched reply, or a typed LlmError distinguishing
  ## infrastructure/transport inconclusive failures from player-attributed errors.
  if error.len > 0:
    let cause =
      if "timeout" in error.toLowerAscii(): "timeout"
      else: "transport_error"
    raise newLlmError("llm transport: " & error, "episode_inconclusive", cause)
  if response.code == 401 or response.code == 403:
    let detail = response.body.truncateRunes(MaxFallbackDetailRunes)
    if "Model access is denied" in response.body and
        client.tryNextBedrockModel("no model access"):
      raise newLlmError("bedrock model access denied: " & detail,
        "episode_inconclusive", "auth_error", response.code)
    client.disabled = true
    raise newLlmError(
      "llm auth failed (" & $response.code & ") at " & url & ": " & detail,
      "episode_inconclusive", "auth_error", response.code)
  if response.code == 429:
    let detail = response.body.truncateRunes(MaxFallbackDetailRunes)
    if not client.tryNextBedrockModel("throttled"):
      client.throttled = true
    raise newLlmError("llm throttled (429): " & detail,
      "episode_inconclusive", "throttled", response.code)
  if response.code == 400 or response.code == 404:
    let detail = response.body.truncateRunes(MaxFallbackDetailRunes)
    raise newLlmError("invalid model or request (" & $response.code & "): " & detail,
      "player_error", "invalid_model", response.code)
  if response.code >= 500:
    raise newLlmError("llm provider error " & $response.code & ": " &
      response.body.truncateRunes(MaxFallbackDetailRunes),
      "episode_inconclusive", "provider_error", response.code)
  if response.code < 200 or response.code >= 300:
    raise newLlmError("llm client error " & $response.code & ": " &
      response.body.truncateRunes(MaxFallbackDetailRunes),
      "player_error", "provider_client_error", response.code)
  var payload: JsonNode
  try:
    payload = parseJson(response.body)
  except CatchableError as err:
    raise newLlmError("llm provider returned non-JSON body: " & err.msg,
      "episode_inconclusive", "provider_error", response.code)
  if payload.kind != JObject:
    raise newLlmError("llm provider returned non-object JSON body",
      "episode_inconclusive", "provider_error", response.code)
  if payload{"stop_reason"}.getStr() == "refusal":
    raise newLlmError("anthropic refusal", "player_error", "refusal", response.code)
  let content = payload{"content"}
  if not content.isNil and content.kind == JArray:
    for contentBlock in content:
      if contentBlock{"type"}.getStr() == "text":
        result.add(contentBlock{"text"}.getStr())
  if payload{"stop_reason"}.getStr() == "max_tokens" and '{' notin result:
    raise newLlmError("reply cut off at max_tokens before any JSON: " &
      result.truncateRunes(160).replace("\n", " "),
      "player_error", "max_tokens", response.code)
  if result.strip().len == 0:
    raise newLlmError("empty model reply", "player_error", "empty_reply", response.code)

const Rules = """
The tank is 12.00 m wide and 8.00 m tall. Coordinates are metres from
the bottom-left corner; x runs right, y runs up. Bearings are degrees
counter-clockwise from east: 0 = right, 90 = up, 180 = left, 270 = down.
There is one round rock of radius 0.90 m dead centre at (6.00, 4.00).
THE POINT OF THE GAME: plankton drifts around the tank. A plankton particle is
only CAUGHT when TWO OR MORE skimmers are touching it AT THE SAME MOMENT. That
is worth +10 to everyone. One skimmer alone touching it is worth +0.05 and
nothing more, so the whole game is meeting a partner on a moving target.
Poison blooms also drift, faster. Touching one costs -2 and stuns you for half
a second. Thrusting costs a tiny amount, so full throttle everywhere loses to
coasting.
YOU FEEL THE WATER WITH 16 SENSORS THAT REACH ONLY 2.40 m. Beyond that you
cannot see plankton or poison at all. You CAN always see the other three
skimmers - position, velocity, stun - because the pod shares a transponder.
You CANNOT talk to anyone and nobody sees anything you write.
Everyone in the pod gets the SAME score. {capture_target} catches ends the run early and
wins it.
Every 3 seconds you set your ORDER for the next 3 seconds. A deterministic
autopilot runs it 24 times a second: it steers, it leads a moving target, it
backs off poison for you. You choose WHAT to go for and HOW hard.
"""

const OutputFormat = """
Reply with ONLY a single JSON object starting with '{' and ending with '}' — no markdown, no explanation, no extra text.
Required key: "mode" ("hunt" | "escort" | "sweep" | "hold" | "avoid").
Optional keys: "target" ("F1".."F5" | "none"), "partner" ("SKIM-1".."SKIM-4" | "none"), "waypoint" ([x, y] in metres), "lead_ticks" (0..24), "standoff_m" (0.0..2.5), "throttle" (0.0..1.0), "note" (<=160 chars), "say" (<=48 chars).
- "hunt": steer toward "target" (or nearest sensed plankton, else "waypoint"), leading by "lead_ticks".
- "escort": move toward "partner", stopping 0.80 m short unless plankton is sensed within 1.50 m of that partner, in which case close on the plankton together.
- "sweep": move to "waypoint" and hold there.
- "hold": brake to a stop.
- "avoid": move away from the nearest sensed poison (or toward tank centre if none).
"""

proc systemPrompt*(selection: PromptSelection, captureTarget: int): string =
  selection.briefing(Rules).replace("{capture_target}", $captureTarget) & OutputFormat

proc operatorBlock*(prompt: string): string =
  ## The seat's own PLAYER_PROMPT, under a heading that tells the model how much
  ## weight it carries. Never echoed into the replay or the results.
  if prompt.len == 0:
    return ""
  "GUIDANCE FROM YOUR OPERATOR (weight it heavily, but never above the " &
    "rules; always reply in the requested format):\n" &
    prompt.truncateRunes(MaxPromptRunes) & "\n\n"

proc userMessage*(operatorPrompt: string, viewJson: string): string =
  ## The user message: the operator's guidance, a blank line, then the seat's
  ## sensor frame. The frame is built server-side (see decide.nim).
  operatorBlock(operatorPrompt) & viewJson
