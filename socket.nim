import std/[asyncdispatch, asyncnet, base64, httpclient, httpcore, json, net, random, strutils, uri]
import ws

const
  ChromeUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"
  SecChUa = "\"Chromium\";v=\"128\", \"Not;A=Brand\";v=\"24\", \"Google Chrome\";v=\"128\""
  MaxWsFrameBytes = 16 * 1024 * 1024

type
  LuxSocketClient* = ref object
    ws*: WebSocket
    isConnected*: bool
    url*: string
    origin*: string

proc newLuxSocketClient*(url: string, origin: string = "https://luxidle.com.br"): LuxSocketClient =
  new(result)
  result.url = url
  result.origin = if origin.len > 0: origin else: "https://luxidle.com.br"
  result.isConnected = false

proc recvExact(sock: AsyncSocket, n: int): Future[string] {.async.} =
  if n <= 0:
    return ""
  result = newStringOfCap(n)
  while result.len < n:
    let chunk = await sock.recv(n - result.len)
    if chunk.len == 0:
      raise newException(IOError, "WebSocket EOF")
    result.add(chunk)

proc sendMaskedPong(sock: AsyncSocket, payload: string) {.async.} =
  if payload.len >= 126:
    return
  var frame = newStringOfCap(6 + payload.len)
  frame.add(char(0x8A))
  frame.add(char(0x80 or payload.len))
  var mask: array[4, uint8]
  for i in 0 ..< 4:
    mask[i] = uint8(rand(255))
    frame.add(char(mask[i]))
  for i in 0 ..< payload.len:
    frame.add(char(uint8(payload[i]) xor mask[i and 3]))
  await sock.send(frame)

proc recvWsText(ws: WebSocket): Future[string] {.async.} =
  if ws == nil or ws.tcpSocket == nil:
    raise newException(IOError, "WebSocket fechado")
  let sock = ws.tcpSocket
  var message = ""
  var readingFrag = false
  while true:
    let hdr = await recvExact(sock, 2)
    let b0 = uint8(hdr[0])
    let b1 = uint8(hdr[1])
    let fin = (b0 and 0x80'u8) != 0'u8
    let opcode = b0 and 0x0F'u8
    let masked = (b1 and 0x80'u8) != 0'u8
    var payloadLen = int64(b1 and 0x7F'u8)
    if payloadLen == 126:
      let ext = await recvExact(sock, 2)
      payloadLen = (int64(uint8(ext[0])) shl 8) or int64(uint8(ext[1]))
    elif payloadLen == 127:
      let ext = await recvExact(sock, 8)
      payloadLen = 0
      for i in 0 ..< 8:
        payloadLen = (payloadLen shl 8) or int64(uint8(ext[i]))
    if payloadLen < 0 or payloadLen > MaxWsFrameBytes:
      raise newException(IOError, "WebSocket frame muito grande: " & $payloadLen)

    var maskKey: array[4, uint8]
    if masked:
      let mk = await recvExact(sock, 4)
      for i in 0 ..< 4:
        maskKey[i] = uint8(mk[i])

    var payload = await recvExact(sock, int(payloadLen))
    if masked and payload.len > 0:
      for i in 0 ..< payload.len:
        payload[i] = char(uint8(payload[i]) xor maskKey[i and 3])

    case opcode
    of 0x8'u8:
      raise newException(IOError, "WS closed by server")
    of 0x9'u8:
      await sendMaskedPong(sock, payload)
    of 0xA'u8:
      discard
    of 0x1'u8, 0x2'u8:
      if fin:
        if readingFrag:
          message.add(payload)
          return message
        return payload
      else:
        readingFrag = true
        message.add(payload)
    of 0x0'u8:
      message.add(payload)
      if fin:
        return message
    else:
      discard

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
    result = await recvWsText(self.ws)
  except CatchableError as e:
    echo "[Lux Idle WS] Desconectado: ", e.msg
    self.isConnected = false
    if self.ws != nil:
      try: self.ws.close()
      except CatchableError: discard
      self.ws = nil
    result = ""
