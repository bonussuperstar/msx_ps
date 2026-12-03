# Guia Tècnica — MSX1 PowerShell Emulator

<p align="left">
  <img src="https://img.shields.io/badge/Docs%20assisted%20by-Google%20Gemini-8E75B2?style=flat-square&logo=googlegemini&logoColor=white" alt="Docs assisted by Google Gemini" />
  <img src="https://img.shields.io/badge/Target-MSX1%20(Z80A%20%2B%20TMS9918A%20%2B%20AY--3--8910)-5455ED?style=flat-square" alt="MSX1 Hardware" />
  <img src="https://img.shields.io/badge/Runtime-PowerShell%205.1%20%7C%207+-5391FE?style=flat-square&logo=powershell&logoColor=white" alt="PowerShell 5.1 | 7+" />
</p>

Aquest document descriu el funcionament intern de `msx1-emu.ps1`, un emulador d'MSX1 d'un sol fitxer que combina gestió d'alt nivell en **PowerShell** amb un nucli d'execució compilat en memòria via `.NET` (`Add-Type`).

---

## 1. Arquitectura general i repartiment de capes

L'emulador separa el control del sistema (lògica de càrrega, anàlisi de ROMs, entrada i interfície) del bucle crític a 3,58 MHz:

| Capa | Llenguatge | Responsabilitats |
| :--- | :--- | :--- |
| **Orquestració i GUI** | **PowerShell** | Resolució i validació de BIOS MSX1, càrrega de C-BIOS, detecció heurística de *mappers*, finestra WinForms, menús, *Drag & Drop*, mapatge de teclat, sondeig XInput i sincronització a 60 FPS. |
| **Nucli d'emulació (`Msx1CoreV2`)** | **C# 5.0 (`Add-Type`)** | CPU Zilog Z80A, MMU d'eslots i *mappers* MegaROM, VDP TMS9918A amb *sprites*, PSG AY-3-8910 i xip de so Konami SCC. |
| **Ponts Win32** | **P/Invoke (`.NET`)** | `WaveOutPlayerV2` sobre `winmm.dll` per a àudio PCM en temps real i `XInputBridgeV2` sobre `xinput1_4.dll` (amb *fallback* a `1_3` i `9_1_0`). |

El codi incrustat es manté estrictament compatible amb **C# 5.0** perquè pugui compilar-se tant a **Windows PowerShell 5.1** (.NET Framework 4.x) com a **PowerShell 7+** (.NET 8+).

---

## 2. Mapa de memòria, Eslots (PPI 8255) i Mappers MegaROM

### 2.1 Sistema d'eslots primaris (Port `0xA8`)
L'espai de 64 KB del Z80 es divideix en 4 pàgines de 16 KB (Pàgines 0–3), però internament el nucli gestiona **8 blocs de 8 KB** (`Slots8[slot][bloc]`) per donar suport natiu als *mappers* de 8 KB sense càlculs addicionals a cada lectura:

| Eslot primari | Contingut | Comportament |
| :--- | :--- | :--- |
| **Eslot 0** | BIOS + MSX-BASIC (32 KB a pàgines 0–1) | Només lectura. Si existeix `cbios_logo_msx1.rom`, es carrega a la pàgina 2 (blocs 4–5). |
| **Eslot 1** | Cartutx ROM / MegaROM | Només lectura (les escriptures disparen la lògica del *mapper* actiu). |
| **Eslot 2** | Lliure | Inicialitzat a `0xFF` (bus flotant). |
| **Eslot 3** | **64 KB RAM** | Lectura i escriptura completes a totes les pàgines. |

Quan la CPU escriu al port `0xA8`, `UpdateActiveMap()` reconstrueix la taula de punters `ActiveRead8[0..7]`. Així, `Fetch8()` i `ReadMem()` accedeixen directament a `ActiveRead8[addr >> 13][addr & 0x1FFF]` en temps constant.

### 2.2 Validació automàtica de BIOS
La funció `Test-Msx1BiosFile` en PowerShell comprova abans de carregar qualsevol fitxer `.rom` que tingui entre 16 KB i 64 KB i que contingui instruccions `JP` (`0xC3`) als vectors estàndard de la BIOS MSX1 (`0x0041` `DISSCR`, `0x0044` `ENASCR` i `0x0047` `WRTVDP`). Això evita confondre cartutxos de jocs o Sub-ROMs amb la BIOS principal.

### 2.3 Detecció heurística i implementació de Mappers
Per a ROMs superiors a 32 KB, `Detect-MsxMapper` (PowerShell pur) recorre el binari cercant instruccions `LD (nnnn), A` (`0x32`) mitjançant `[Array]::IndexOf` i puntua les adreces de commutació trobades:

| Mapper | Mida de banc | Adreces de selecció (Eslot 1) | Particulars |
| :--- | :--- | :--- | :--- |
| **Plain** | — | Cap | Col·locació automàtica segons capçalera `"AB"` a `0x0000` o `0x4000` (8–64 KB). |
| **Konami** | 8 KB | `0x6000`, `0x8000`, `0xA000` | Banc 0 (`0x4000–0x5FFF`) fix al bloc 0. |
| **Konami SCC** | 8 KB | `0x5000`, `0x7000`, `0x9000`, `0xB000` | Escriure `0x3F` a `0x9000` activa els registres d'àudio SCC a `0x9800–0x9FFF`. |
| **ASCII8** | 8 KB | `0x6000`, `0x6800`, `0x7000`, `0x7800` | Tots 4 bancs arrenquen al bloc 0. |
| **ASCII16** | 16 KB | `0x6000` (`0x4000`), `0x7000` (`0x8000`) | Commuta parells consecutius de blocs de 8 KB. |

---

## 3. CPU Zilog Z80A

* **Rellotge i temporització:** 3,579545 MHz dividits en **262 *scanlines* NTSC** a **228 cicles per línia** (~59.736 cicles/fotograma, ~60 Hz).
* **Conjunt d'instruccions:**
  * Taula base `0x00–0xFF` incloent-hi `DAA`, intercanvis de bancs alternatius (`EX AF, AF'`, `EXX`), `RST` i `HALT`.
  * Prefix `0xCB`: rotacions, desplaçaments i manipulació de bits (`BIT`, `SET`, `RES`).
  * Prefixos `0xDD` (`IX`) i `0xFD` (`IY`): desplaçaments amb signe `(IX+d)` / `(IY+d)`, registres no documentats `IXH`/`IXL`/`IYH`/`IYL` i combinacions `DDCB`/`FDCB`.
  * Prefix `0xED`: operacions de bloc (`LDI/LDIR`, `LDD/LDDR`, `CPI/CPIR`, `INI/INIR`, `OUTI/OTIR`), aritmètica de 16 bits (`ADC/SBC HL, ss`), `IN r, (C)`, `OUT (C), r`, `NEG`, `RLD`, `RRD` i `RETI/RETN`.
* **Interrupcions (Mode IM 1):** Quan `VdpStatus` activa el bit 7 (línia 192) i estan habilitats tant `IFF1` com el bit 5 de `VdpRegs[1]`, la CPU desbloqueja un possible estat `HALT`, deshabilita interrupcions, empila `PC` i salta a `0x0038`. El flag `EiDelay` reprodueix el retard d'una instrucció després d'`EI` (`0xFB`).

---

## 4. Vídeo: VDP TMS9918A

El VDP es renderitza **línia a línia** (*scanlines* `0..191`) sobre un *framebuffer* lineal `int[256 * 192]` en format `32bppRgb`:

* **Ports:** `0x98` (lectura/escriptura VRAM amb *buffer* de prelectura i autoincrement de 14 bits) i `0x99` (escriptura de registres `0..7`, adreça VRAM en 2 passos via `VdpLatch` i lectura del registre d'estat que neteja els bits de VBlank/col·lisió).
* **Modes suportats:**
  * **SCREEN 0 (Text 1):** 40×24 caràcters de 6×8 píxels amb marges laterals de 8 píxels.
  * **SCREEN 1 (Graphic 1):** 32×24 *tiles* de 8×8 amb 1 byte de color per cada 8 caràcters.
  * **SCREEN 2 (Graphic 2):** 3 bancs verticals de 256 *tiles* (usat pel logotip d'MSX i la majoria de jocs), aplicant màscares de patró i color per banc i respectant la transparència del **Color 0** (mostra el color de fons de `VdpRegs[7]`).
  * **SCREEN 3 (Multicolor):** 64×48 blocs de 4×4 píxels.
* **Sprites (32 per fotograma):** suport per a mides 8×8 i 16×16, factor d'ampliació 2x (`MAG`), desplaçament *Early Clock* (-32 px), aturada a `Y = 0xD0`, límit de maquinari de **4 *sprites* per *scanline*** (flag 5è *sprite* `0x40`) i detecció de col·lisió per píxel (`SpriteMask[256]` activant el bit `0x20`).
* **Bolcat a pantalla:** `Marshal.Copy` transfereix el *framebuffer* a un `System.Drawing.Bitmap` bloquejat amb `LockBits`, i l'event `Paint` del `PictureBox` l'escala a 2x/3x amb `InterpolationMode.NearestNeighbor`.

---

## 5. Subsistema d'Àudio PCM (`winmm.dll`)

Després de cada instrucció del Z80, `StepAudio(deltaCycles)` avança els sintetitzadors amb precisió de cicle i acumula mostres a **44.100 Hz** (16 bits mono, ~735 mostres per fotograma):

1. **PSG AY-3-8910 (Ports `0xA0–0xA2`):**
   * 3 generadors d'ona quadrada amb període de 12 bits a `f_CPU / 16` (~223,7 kHz).
   * Generador de soroll amb registre LFSR de 17 bits i generador d'envolupant amb les 16 formes (`Reg 13`) a meitat de freqüència.
   * Taula logarítmica de 16 nivells (`PsgVolTable`, ~3 dB/pas).
2. **Konami SCC (K051649):**
   * 5 canals *wavetable* de 32 mostres amb signe (`sbyte`, els canals 4 i 5 comparteixen taula d'ona a l'offset `96..127`), període de 12 bits i volum individual de 4 bits.
3. **Clic de teclat MSX1:**
   * Pols d'1 bit generat pel bit 7 del port `0xAA` del PPI 8255.
4. **Filtre DC i cua `waveOut`:**
   * Un filtre passa-alt de primer ordre (`y[n] = x[n] - x[n-1] + 0.995 * y[n-1]`) elimina el desplaçament de corrent continu de la senyal unipolar.
   * `WaveOutPlayerV2` gestiona un *ring buffer* de 6 blocs amb `GCHandleType.Pinned` i estructures `WAVEHDR` reservades en memòria no gestionada (`AllocHGlobal`). El bucle de PowerShell regula la cadència de fotogrames consultant `GetQueuedCount()`.

---

## 6. Entrada: Teclat (PPI 8255) i Joysticks (XInput)

* **Teclat:** Els esdeveniments `KeyDown` i `KeyUp` de WinForms modifiquen els bits actius a nivell baix de `KeyMatrix[0..10]`. La BIOS selecciona la fila escrivint als bits `0..3` del port `0xAA` (o via mode BSR al port `0xAB`) i llegeix la fila pel port `0xA9`.
* **Joysticks XInput:** A cada fotograma, PowerShell crida `[XInputBridgeV2]::Poll($script:Emu.JoyState)`. Quan el Z80 llegeix el registre **14 del PSG** (port `0xA2`), el nucli consulta el bit 6 del registre **15 del PSG** per seleccionar el Port 1 (`JoyState[0]`) o el Port 2 (`JoyState[1]`), amb bits actius a nivell baix (`0=Amunt`, `1=Avall`, `2=Esquerra`, `3=Dreta`, `4=Trigger A`, `5=Trigger B`).
