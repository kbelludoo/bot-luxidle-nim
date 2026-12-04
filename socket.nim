import std/[asyncdispatch, base64, httpclient, httpcore, json, net, random, strutils, uri]
import ws

const
  ChromeUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"
  SecChUa = "\"Chromium\";v=\"128\", \"Not;A=Brand\";v=\"24\", \"Google Chrome\";v=\"128\""

type
  LuxSocketClient* = ref object
    ws*: WebSocket
    isConnected*: bool
    url*: string
    origin*: string

proc newLuxSocketClient*(url: string, origin: string = "https://luxidle.com"): LuxSocketClient =
  new(result)
  result.url = url
  result.origin = if origin.len > 0: origin else: "https://luxidle.com"
  result.isConnected = false

proc connectWebSocketStealth*(url: string, origin: string): Future[WebSocket] {.async.} =
  var ws = WebSocket()
  ws.masked = true
  
  var uri = parseUri(url)
  case uri.scheme
  of "wss": uri.scheme = "https"
  of "ws": uri.scheme = "http"
  else:
    raise newException(WebSocketError, "Scheme " & uri.scheme & " not supported")

  var secStr = newString(16)
  for i in 0 ..< secStr.len:
    secStr[i] = char rand(255)
  let secKey = base64.encode(secStr)

  let client = newAsyncHttpClient()
  var upgraded = false
  defer:
    if not upgraded:
      try: client.close()
      except CatchableError: discard

  client.headers = newHttpHeaders({
    "Connection": "Upgrade",
    "Upgrade": "websocket",
    "Sec-WebSocket-Version": "13",
    "Sec-WebSocket-Key": secKey,
    "User-Agent": ChromeUserAgent,
    "Origin": origin,
    "sec-ch-ua": SecChUa,
    "sec-ch-ua-mobile": "?0",
    "sec-ch-ua-platform": "\"Windows\"",
    "Accept-Encoding": "gzip, deflate, br, zstd",
    "Accept-Language": "pt-BR,pt;q=0.9,en-US;q=0.8,en;q=0.7"
  })

  var res = await client.get($uri)
  let hasUpgrade = res.headers.getOrDefault("Upgrade")
  if hasUpgrade.toLowerAscii() != "websocket":
    raise newException(WebSocketFailedUpgradeError, "Falha no upgrade para WebSocket")

  ws.tcpSocket = client.getSocket()
  upgraded = true
  ws.readyState = Open
  return ws

proc connect*(self: LuxSocketClient): Future[bool] {.async.} =
  if self.ws != nil:
    try: self.ws.close()
    except CatchableError: discard
    self.ws = nil
  try:
    echo "[Lux Idle WS Stealth] Conectando a ", self.url
    self.ws = await connectWebSocketStealth(self.url, self.origin)
    self.isConnected = true
    result = true
  except CatchableError as e:
    echo "[Lux Idle WS Stealth] Erro de conexão WebSocket: ", e.msg
    self.isConnected = false
    result = false

proc sendJson*(self: LuxSocketClient, val: JsonNode): Future[bool] {.async.} =
  if self == nil or not self.isConnected or self.ws == nil:
    return false
  try:
    await self.ws.send($val)
    result = true
  except CatchableError as e:
    echo "[Lux Idle WS] Erro ao enviar pacote: ", e.msg
    self.isConnected = false
    if self.ws != nil:
      try: self.ws.close()
      except CatchableError: discard
      self.ws = nil
    result = false

proc readMessage*(self: LuxSocketClient): Future[string] {.async.} =
  if self == nil or not self.isConnected or self.ws == nil:
    return ""
  try:
    result = await self.ws.receiveStrPacket()
  except CatchableError as e:
    self.isConnected = false
    if self.ws != nil:
      try: self.ws.close()
      except CatchableError: discard
      self.ws = nil
    result = ""
