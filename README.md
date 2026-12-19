# pro-bridge

Servidor DSU (protocolo CemuHook) para macOS que lê controles com **SDL3** e os entrega a emuladores como o **Astris**.

## Por que existe

No macOS, o framework GameController da Apple recebe o **Switch Pro Controller via Bluetooth** com o analógico esquerdo quebrado: ele chega como D-pad digital (-1/0/1) e o eixo analógico nunca é reportado. O Astris lê controles por esse framework, então o personagem só anda pelo D-pad ([Astris.Binaries#281](https://github.com/V380-Ori/Astris.Binaries/issues/281)).

O SDL3 lê o controle direto por HID (o mesmo caminho do Ryujinx Canary, onde o controle funciona). O pro-bridge usa o SDL3 e repassa botões, analógicos e giroscópio por DSU, que o Astris aceita como controle completo.

## Requisitos

- macOS em Apple Silicon
- [Homebrew](https://brew.sh) com `cmake` e `libusb`: `brew install cmake libusb`
- O `make` baixa e compila um SDL3 próprio em `third_party/sdl3` (branch `release-3.4.x` + `patches/sdl-switch2-macos-usb.patch`).

### Controles de Switch 2

O SDL do Homebrew vem sem libusb e por isso sem o driver dos controles de Switch 2 (Pro Controller 2, Joy-Con 2, GameCube NSO). E no macOS o SDL original tenta abrir o controle inteiro pela libusb, o que o sistema bloqueia. O patch faz o macOS abrir a parte HID e usa a libusb só na interface de inicialização (bulk), que não precisa de permissão especial.

No macOS só um processo consegue a interface bulk; os outros (Wine, Ryujinx) leem só o HID e pegam a calibração dos analógicos e do giroscópio que o pro-bridge salva em `~/Library/Caches/sdl-switch2-<pid>.cal`. Sem vibração nesses.

**Sem fio (só o Pro Controller de Switch 2):** por Bluetooth esses controles usam um protocolo BLE próprio que o SDL não suporta, então o pro-bridge conecta direto pelo CoreBluetooth (`src/ble.m`, protocolo de [ndeadly/switch2_controller_research](https://github.com/ndeadly/switch2_controller_research)) e entrega os relatórios a um controle virtual do SDL: daí em diante é o mesmo caminho do cabo. Segure o SYNC do controle até as luzes correrem: a luz do jogador 1 acende quando ele estiver pronto (menos de 1 s depois de achado; a calibração fica salva em `~/Library/Caches/pro-bridge-bluetooth.dat`). Apertar um botão não basta: assim o controle chama só o console com que está pareado, num anúncio endereçado a ele que o Mac não vê. Na primeira vez o macOS pede a permissão de Bluetooth para o pro-bridge (o `Info.plist` vai embutido no binário). Sem pareamento: o controle continua pareado com o console. Cerca de 44 relatórios por segundo, com movimento; sem vibração. Os ports (TOTK/BOTW) o leem por DSU. Programas que usam o SDL com o patch (Wine do MacWineGames, Ryujinx) também o recebem: só o pro-bridge pode segurar a conexão Bluetooth, então o patch faz o SDL deles pegar o slot do pro-bridge marcado como sem fio (MAC `SW2B…`) e criar um controle virtual (`SDL_ProBridgeUpdate`, `SDL_PRO_BRIDGE=0` desliga). O controle no cabo não é repassado, então não duplica. Os botões ficam como no cabo: fora do Wine o controle virtual se identifica como o Pro Controller de Switch 2 (o Ryujinx lê os botões pelo nome); no Wine (sdl2-compat) é um controle genérico com A e B trocados (lá o cabo tem A e B pelo nome, conferido no Resident Evil 2) e também X e Y trocados (só no sem fio, pedido para o Resident Evil 2). `--no-bluetooth` desliga.

## Compilar e rodar

```sh
make
./pro-bridge            # escuta em 127.0.0.1:26760
./pro-bridge --verbose  # mostra os valores dos analógicos a cada 0,5 s
```

Opções: `--host`, `--port`, `--no-motion`, `--no-gyro-calibration`, `--right-stick-gain <0,5–2,0>`, `--positional`, `--no-bluetooth`, `--verbose`.

`--right-stick-gain` multiplica o analógico direito (radial, sem distorcer as diagonais, limitado à borda): com `1.25` a câmera chega à velocidade máxima com 80% do curso. O LaunchAgent usa `1.25`.

### Movimento

O giroscópio vai nos eixos do SDL e a aceleração no referencial dos ports MacNativeGames (o mesmo do Pro Controller lido por HID: x direita, y ponta, z saindo da face; de face para cima, z = -1 g). Os dois foram conferidos entre si. O carimbo de tempo do movimento fica preso ao relógio do Mac (o do controle de Switch 2 adianta ~0,6%), senão os ports ressincronizam cerca de uma vez por segundo e a mira dá trancos.

No TOTK e no BOTW o lado a lado do giroscópio sai invertido com o controle de Switch 2; os ícones da Dock abrem os jogos com `TOTK_GYRO_AXES=-x,y,z` (LSEnvironment) para espelhar.

### Calibração do giroscópio

Alguns controles (principalmente compatíveis) têm desvio no giroscópio: parado, ele marca alguns graus por segundo e a mira anda sozinha. O pro-bridge recalibra sempre que o controle fica **parado por 1 segundo** (ex.: apoiado na mesa), desconta esse desvio e aplica uma zona morta de 0,3 °/s. A calibração fica salva em `~/Library/Application Support/fullstackgabe/pro-bridge/` e é carregada na próxima conexão.

Se o controle não aparecer, libere o Terminal em **Ajustes do Sistema → Privacidade e Segurança → Monitoramento de Entrada**.

## Iniciar junto com o Mac

```sh
make install-agent    # instala um LaunchAgent: inicia no login e reinicia se cair
make uninstall-agent  # remove
```

Log em `~/Library/Logs/pro-bridge.log`.

## Configurar no Astris

1. Conecte o Pro Controller por Bluetooth e deixe o `pro-bridge` rodando.
2. Nas configurações de controle do Astris, escolha o controle **DSU** para o Player 1, com servidor `127.0.0.1` e porta `26760`, **Slot 0** (o primeiro controle; o log do pro-bridge chama de "Slot 1").
3. Deixe **Swap A/B and X/Y desligado**: o pro-bridge já envia os botões do jeito que o Astris espera.
4. Não deixe o Pro Controller nativo (GameController) ligado a outro player, senão o mesmo controle entra duas vezes.

## Mapeamento

| Pro Controller | DSU |
| --- | --- |
| A / B / X / Y | Cruz / Círculo / Quadrado / Triângulo (o Astris lê o DSU por rótulo Xbox; `--positional` envia pelas posições físicas) |
| L / R / ZL / ZR | L1 / R1 / L2 / R2 |
| − / + | Share / Options |
| Home | PS |
| Captura | Touchpad (clique) |
| Analógicos | 0–255, centro 128, Y positivo para cima |
| Giroscópio | rotação em graus/s nos eixos do SDL (x direita, y cima, z na direção do jogador); aceleração em g no referencial dos ports (ver Movimento) |

Até 4 controles, nos slots 0 a 3 do DSU, por ordem de conexão.
