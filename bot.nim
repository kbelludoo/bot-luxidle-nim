import std/[asyncdispatch, json, strformat, strutils, times]
import types, socket, stealth, mini_ia

type
  BotInstance* = ref object
    config*: AccountConfig
    socket*: LuxSocketClient
    character*: CharacterState
    running*: bool
    banned*: bool
    isHunting*: bool
    isInGame*: bool
    hasSentPlay*: bool
    kills*: int64
    gold*: int64
    exp*: int64
    lastExp*: int64
    currentLevel*: int
    inGameTicks*: int
    partyTick*: int
    partyJoined*: seq[string]
    cbState*: string
    fatigue*: float

proc isPartyLeader(self: BotInstance): bool =
  self.config.settings.autoParty and
    self.config.settings.partyLeader.len > 0 and
    self.config.settings.partyLeader.toLowerAscii() == self.config.credentials.characterName.toLowerAscii()

proc isPartyMember(self: BotInstance): bool =
  self.config.settings.autoParty and
    self.config.settings.partyLeader.len > 0 and
    self.config.settings.partyLeader.toLowerAscii() != self.config.credentials.characterName.toLowerAscii()

proc newBotInstance*(config: AccountConfig): BotInstance =
  new(result)
  result.config = config
  let wsUrl = if config.credentials.origin.len == 0:
                "wss://luxidle.com.br/ws?livro=1&cacadas=1"
              else:
                var orig = config.credentials.origin
                let scheme = if orig.startsWith("https"): "wss" else: "ws"
                var host = orig.replace("https://", "").replace("http://", "").strip(chars = {'/'})
                scheme & "://" & host & "/ws?livro=1&cacadas=1"
  result.socket = newLuxSocketClient(wsUrl, "https://luxidle.com.br", config.bindIP)
  result.running = false
  result.banned = false
  result.isHunting = false
  result.isInGame = false
  result.hasSentPlay = false
  result.kills = 0
  result.gold = 0
  result.exp = 0
  result.lastExp = 0
  result.currentLevel = 1
  result.inGameTicks = 0
  result.partyTick = 0
  result.partyJoined = @[]
  result.cbState = "Closed"
  result.fatigue = 0.0

proc isBanMessage(msg: string): bool =
  let low = msg.toLowerAscii()
  ("ban" in low) or ("suspens" in low) or ("bloquead" in low)

proc stopBanned(self: BotInstance, msg: string) =
  self.banned = true
  self.running = false
  self.isHunting = false
  self.isInGame = false
  self.cbState = "Banned"
  echo fmt"🚫 [{self.config.name}] CONTA BANIDA ({msg}) — encerrando bot desta conta para liberar memória."
  self.socket.disconnect()

proc extractFirstCharName(raw: string): string =
  let marker = "\"characters\":[{\"name\":\""
  let idx = raw.find(marker)
  if idx < 0:
    return ""
  let startPos = idx + marker.len
  let endPos = raw.find('"', startPos)
  if endPos > startPos:
    return raw[startPos ..< endPos]
  return ""

proc handleMessage*(self: BotInstance, raw: string) {.async.} =
  try:
    let headLen = if raw.len < 96: raw.len else: 96
    let head = raw[0 ..< headLen]

    if "\"t\":\"account\"" in head:
      echo fmt"👤 [{self.config.name}] Conta carregada no Lux Idle."
      if not self.hasSentPlay:
        var selectedName = self.config.credentials.characterName
        if selectedName.len == 0:
          selectedName = extractFirstCharName(raw)
        if selectedName.len > 0:
          self.hasSentPlay = true
          echo fmt"🎮 [{self.config.name}] Entrando no personagem: {selectedName}"
          discard await self.socket.sendJson(%*{"t": "play", "name": selectedName})
      return

    if "\"t\":\"welcome\"" in head:
      self.isInGame = true
      # Welcome also contains level/gold/exp/hunt near character, or wait for state updates;
      # Check if hunt active substring appears without full DOM parse if needed, or let state update it.
      echo fmt"🎮 [{self.config.name}] Personagem entrou no jogo (welcome)."
      return

    if "\"t\":\"actionCatalog\"" in head or raw.len > 250_000:
      return

    let node = parseJson(raw)
    let t = node{"t"}.getStr("")
    case t
    of "state":
      self.isInGame = true
      if node.hasKey("character") and node["character"].kind == JObject:
        let c = node["character"]
        let lvl = c{"level"}.getInt(0)
        let goldVal = c{"gold"}.getBiggestInt(0)
        let expVal = c{"exp"}.getBiggestInt(0)
        let cName = c{"name"}.getStr("")
        if lvl > 0:
          self.currentLevel = lvl
          self.character.level = lvl
        if goldVal > 0:
          self.gold = goldVal
          self.character.gold = goldVal
        if expVal > 0:
          if self.lastExp > 0 and expVal > self.lastExp:
            self.exp += (expVal - self.lastExp)
            inc self.kills
          self.lastExp = expVal
        if cName.len > 0:
          self.character.name = cName
      if node.hasKey("hunt"):
        if node["hunt"].kind == JObject and node["hunt"].len > 0:
          self.isHunting = true
        elif node["hunt"].kind == JNull:
          self.isHunting = false
          self.partyJoined = @[]
    of "notice", "error":
      let msg = node{"message"}.getStr(node{"msg"}.getStr(""))
      if msg.len > 0:
        if isBanMessage(msg):
          self.stopBanned(msg)
          return
        echo fmt"ℹ️ [{self.config.name}] [{t}] {msg}"
        if t == "error" and msg.endsWith("já está na sua caçada"):
          let parts = msg.split(' ')
          if parts.len > 0:
            let mLow = parts[0].toLowerAscii()
            if mLow.len > 0 and mLow notin self.partyJoined:
              self.partyJoined.add(mLow)
    of "authError":
      let msg = node{"message"}.getStr(node{"msg"}.getStr(""))
      if isBanMessage(msg):
        self.stopBanned(msg)
        return
      if msg.len > 0:
        echo fmt"ℹ️ [{self.config.name}] [authError] {msg}"
      await sleepAsync(30000)
      self.socket.disconnect()
    of "grupoConvite":
      let fromUser = node{"from"}.getStr("")
      echo fmt"👥 [{self.config.name}] Convite de grupo recebido de '{fromUser}'. Aceitando..."
      discard await self.socket.sendJson(%*{"t": "grupo", "action": "aceitar"})
    of "partyInvite":
      let fromUser = node{"from"}.getStr("")
      echo fmt"⚔️ [{self.config.name}] Convite de caçada em party recebido de '{fromUser}'. Aceitando..."
      discard await self.socket.sendJson(%*{"t": "party", "action": "accept"})
      self.isHunting = true
    of "pedidoDeEntrada":
      let fromUser = node{"from"}.getStr("")
      echo fmt"✅ [{self.config.name}] Pedido de entrada na caçada de '{fromUser}'. Aceitando..."
      discard await self.socket.sendJson(%*{"t": "party", "action": "aceitarPedido"})
    of "pong", "coinMarket":
      discard
    else:
      discard
  except CatchableError:
    discard

proc performAutomationTick*(self: BotInstance) {.async.} =
  if not self.socket.isConnected or not self.isInGame: return

  inc self.inGameTicks
  inc self.partyTick

  if self.isPartyLeader():
    if self.partyTick == 1 or self.partyTick mod 5 == 0:
      var pendingMembers: seq[string] = @[]
      for m in self.config.settings.partyMembers:
        if m.toLowerAscii() notin self.partyJoined:
          pendingMembers.add(m)
      if pendingMembers.len > 0:
        let membersStr = pendingMembers.join(", ")
        echo fmt"📣 [{self.config.name}] Enviando convites de party para {membersStr}..."
        for m in pendingMembers:
          if not self.isHunting:
            discard await self.socket.sendJson(%*{"t": "grupo", "action": "convidar", "name": m})
          else:
            discard await self.socket.sendJson(%*{"t": "party", "action": "invite", "name": m})
          await pacingDelay(150, 300)

    if self.inGameTicks >= 4 and self.config.settings.autoHunt and not self.isHunting:
      var target = self.config.settings.huntTarget
      if target.len == 0 or target == "auto":
        if self.currentLevel < 25: target = "troll-cave"
        elif self.currentLevel < 90: target = "dark-pyramid"
        else: target = "drefia-wyrm-caves"
      echo fmt"⚔️ [{self.config.name}] Iniciando caçada em grupo em '{target}'..."
      discard await self.socket.sendJson(%*{
        "t": "startHunt",
        "huntId": target,
        "strategy": "nearest",
        "mode": "cycle"
      })
      self.isHunting = true
      await pacingDelay(300, 500)
  elif self.isPartyMember():
    if not self.isHunting and self.inGameTicks >= 6 and self.partyTick mod 7 == 0:
      echo fmt"🙋 [{self.config.name}] Pedindo entrada na caçada de '{self.config.settings.partyLeader}'..."
      discard await self.socket.sendJson(%*{"t": "party", "action": "pedir", "name": self.config.settings.partyLeader})
      await pacingDelay(200, 400)
  else:
    if self.config.settings.autoHunt and not self.isHunting:
      var target = self.config.settings.huntTarget
      if target.len == 0 or target == "auto":
        if self.currentLevel < 25: target = "troll-cave"
        elif self.currentLevel < 90: target = "dark-pyramid"
        else: target = "drefia-wyrm-caves"
      echo fmt"⚔️ [{self.config.name}] Iniciando caçada em '{target}'..."
      discard await self.socket.sendJson(%*{
        "t": "startHunt",
        "huntId": target,
        "strategy": "nearest",
        "mode": "cycle"
      })
      self.isHunting = true
      await pacingDelay(300, 500)

proc readerLoop*(self: BotInstance) {.async.} =
  while self.running and self.socket.isConnected:
    let msg = await self.socket.readMessage()
    if msg.len > 0:
      await self.handleMessage(msg)
    else:
      break

proc runLoop*(self: BotInstance) {.async.} =
  self.running = true
  echo fmt"🚀 Bot [{self.config.name}] (Lux Idle Online) conectado com protocolo nativo."
  var miniIa = novaMiniIaLuxIdle()
  var desconexoesSeguidas = 0
  var conectadoDesde = epochTime()

  while self.running and not self.banned:
    let connected = await self.socket.connect()
    if connected:
      conectadoDesde = epochTime()
    if connected:
      # Handshake inicial
      discard await self.socket.sendJson(%*{"t": "delta", "on": true, "sessao": true, "fundo": true})
      discard await self.socket.sendJson(%*{"t": "oculta", "on": false})

      let token = self.config.credentials.token
      if token.len > 0 and token != "seu-token-de-sessao-ou-jwt":
        discard await self.socket.sendJson(%*{"t": "resume", "token": token})
      elif self.config.credentials.email.len > 0:
        discard await self.socket.sendJson(%*{
          "t": "login",
          "email": self.config.credentials.email,
          "password": self.config.credentials.password
        })

      asyncCheck self.readerLoop()

      var pingTimer = 0
      while self.running and self.socket.isConnected:
        await self.performAutomationTick()

        inc pingTimer
        if pingTimer >= 6: # a cada ~18s (6 x 3s)
          pingTimer = 0
          let nowMs = (epochTime() * 1000).int64
          discard await self.socket.sendJson(%*{"t": "ping", "at": nowMs})

        let delayMs = applyJitter(3000, 0.20)
        await sleepAsync(delayMs)
    else:
      echo fmt"⚠️ [{self.config.name}] Falha na conexão WS. Reconectando em breve..."

    if self.running and not self.banned:
      self.isHunting = false
      self.isInGame = false
      self.hasSentPlay = false
      self.inGameTicks = 0
      self.partyTick = 0
      self.partyJoined = @[]
      # Mini IA especialista: ajusta so a espera de reconexao,
      # com limite; nenhuma regra do jogo muda.
      inc desconexoesSeguidas
      let medidasIa = MedidasLuxIdle(
        desconexoesSeguidas: desconexoesSeguidas.float,
        minutosConectado: (epochTime() - conectadoDesde) / 60.0,
        falhasPing: 0.0,
        nivel: self.currentLevel.float)
      let espera = miniIa.reconexaoMs(medidasIa)
      miniIa.registrarResultado(medidasIa,
        (epochTime() - conectadoDesde) > 60.0)
      if (epochTime() - conectadoDesde) > 60.0:
        desconexoesSeguidas = 0
      let reconnDelay = applyJitter(espera, 0.20)
      await sleepAsync(reconnDelay)

  self.socket.disconnect()
  echo fmt"🛑 Bot [{self.config.name}] finalizado."
