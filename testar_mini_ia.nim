## Teste da mini IA do bot-luxidle-nim: empacotamento ternario,
## limite do ajuste e aprendizado mudando a saida.
import std/[unittest, os, strutils]
import mini_ia

suite "mini IA bot-luxidle-nim":
  test "empacotamento ternario 5 por byte sem erro":
    var pesos: seq[int]
    for i in 0 ..< 20: pesos.add((i mod 3) - 1)
    let bytes = empacotarTernario(pesos)
    check bytes.len == 4
    check desempacotarTernario(bytes, 20) == pesos

  test "sem dados devolve a base e extremo respeita o limite":
    let ia = novaMiniIaLuxIdle("")
    check ia.reconexaoMs(MedidasLuxIdle()) == AjusteBase
    var m = MedidasLuxIdle()
    m.desconexoesSeguidas = 1000.0
    let ajuste = ia.reconexaoMs(m)
    check ajuste >= AjusteMinimo and ajuste <= AjusteMaximo

  test "aprendizado muda a saida":
    var ia = novaMiniIaLuxIdle("")
    var m = MedidasLuxIdle()
    m.desconexoesSeguidas = 5.0
    let antes = ia.reconexaoMs(m)
    for _ in 1 .. 30:
      ia.registrarResultado(m, funcionou = false)
    let depois = ia.reconexaoMs(m)
    echo "  ajuste antes=", antes, " depois de aprender=", depois,
         " pesos=", ia.pesos, " empacotados=", ia.pesosEmpacotados().len, " byte(s)"
    check depois != antes
  test "log persistente: aprende, grava legivel e retoma ao reiniciar":
    let caminho = getTempDir() / "mini_ia_bot-luxidle-nim_teste.log"
    if fileExists(caminho): removeFile(caminho)
    var ia = novaMiniIaLuxIdle(caminho)
    var m = MedidasLuxIdle()
    m.desconexoesSeguidas = 5.0
    for _ in 1 .. 30:
      ia.registrarResultado(m, funcionou = false)
    check fileExists(caminho)
    let conteudo = readFile(caminho)
    check "entradas=" in conteudo
    check "resultado=ruim" in conteudo
    check "pesos=" in conteudo
    echo "  ultima linha do log: ", conteudo.splitLines()[^2]
    var retomada = novaMiniIaLuxIdle(caminho)
    check retomada.pesos == ia.pesos
    check retomada.reconexaoMs(m) == ia.reconexaoMs(m)
    removeFile(caminho)
    check novaMiniIaLuxIdle(caminho).pesos == novaMiniIaLuxIdle("").pesos
    writeFile(caminho, "linha corrompida sem pesos\\n")
    check novaMiniIaLuxIdle(caminho).pesos == novaMiniIaLuxIdle("").pesos
    removeFile(caminho)
