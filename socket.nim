import std/[asyncdispatch, asyncnet, base64, httpclient, httpcore, json, net, random, strutils, uri]
import ws

const
  ChromeUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"
  SecChUa = "\"Chromium\";v=\"128\", \"Not;A=Brand\";v=\"24\", \"Google Chrome\";v=\"128\""
  MaxWsFrameBytes = 16 * 1024 * 1024

when defined(ssl):
  var sharedSslCtx {.threadvar.}: SslContext
  proc getSharedSslCtx(): SslContext =
    if sharedSslCtx.isNil:
      sharedSslCtx = newContext(verifyMode = CVerifyNone)
    return sharedSslCtx

type
  LuxSocketClient* = ref object
    ws*: WebSocket
    isConnected*: bool
    url*: string
    origin*: string
    bindIP*: string

proc newLuxSocketClient*(url: string, origin: string = "https://luxidle.com.br", bindIP: string = ""): LuxSocketClient =
  new(result)
  result.url = url
  result.origin = if origin.len > 0: origin else: "https://luxidle.com.br"
  result.bindIP = bindIP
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

proc connectWebSocketStealth*(url: string, origin: string, bindIP: string = ""): Future[WebSocket] {.async.} =
  var ws = WebSocket()
  ws.masked = true

  let uri = parseUri(url)
  let isTls = case uri.scheme
    of "wss": true
    of "ws": false
    else:
      raise newException(WebSocketError, "Scheme " & uri.scheme & " not supported")

  let host = uri.hostname
  let port = if uri.port.len > 0: parseInt(uri.port) else: (if isTls: 443 else: 80)
  var path = if uri.path.len > 0: uri.path else: "/"
  if uri.query.len > 0:
    path.add("?" & uri.query)

  var secStr = newString(16)
  for i in 0 ..< secStr.len:
    secStr[i] = char rand(255)
  let secKey = base64.encode(secStr)

  let sock = newAsyncSocket()
  var ok = false
  defer:
    if not ok:
      try: sock.close()
      except CatchableError: discard

  if bindIP.len > 0:
    sock.bindAddr(Port(0), bindIP)

  await sock.connect(host, Port(port))
  when defined(ssl):
    if isTls:
      let ctx = getSharedSslCtx()
      ctx.wrapConnectedSocket(sock, handshakeAsClient, host)

  let req =
    "GET " & path & " HTTP/1.1\r\n" &
    "Host: " & host & "\r\n" &
    "Upgrade: websocket\r\n" &
    "Connection: Upgrade\r\n" &
    "Sec-WebSocket-Key: " & secKey & "\r\n" &
    "Sec-WebSocket-Version: 13\r\n" &
    "Origin: " & origin & "\r\n" &
    "User-Agent: " & ChromeUserAgent & "\r\n" &
    "Accept-Language: pt-BR,pt;q=0.9,en-US;q=0.8,en;q=0.7\r\n" &
    "\r\n"
  await sock.send(req)

  let statusLine = await sock.recvLine()
  if "101" notin statusLine:
    raise newException(WebSocketFailedUpgradeError, "Falha no upgrade para WebSocket: " & statusLine)
  while true:
    let line = await sock.recvLine()
    if line.len == 0 or line == "\r\n":
      break

  ws.tcpSocket = sock
  ok = true
  ws.readyState = Open
  return ws

proc connect*(self: LuxSocketClient): Future[bool] {.async.} =
  if self.ws != nil:
    try: self.ws.close()
    except CatchableError: discard
    self.ws = nil
  try:
    echo "[Lux Idle WS Stealth] Conectando a ", self.url, " (bindIP=", self.bindIP, ")"
    self.ws = await connectWebSocketStealth(self.url, self.origin, self.bindIP)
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

proc disconnect*(self: LuxSocketClient) =
  if self == nil: return
  self.isConnected = false
  if self.ws != nil:
    try: self.ws.close()
    except CatchableError: discard
    self.ws = nil

proc readMessage*(self: LuxSocketClient): Future[string] {.async.} =
  if self == nil or not self.isConnected or self.ws == nil:
    return ""
  try:
    result = await recvWsText(self.ws)
  except CatchableError as e:
    echo "[Lux Idle WS] Desconectado: ", e.msg
    self.disconnect()
    result = ""
