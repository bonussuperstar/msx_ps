# MSX1 PowerShell Emulator (`msx1-emu.ps1`)

<p align="center">
  <img src="https://img.shields.io/badge/Built%20with-Gemini-8E75B2?style=for-the-badge&logo=googlegemini&logoColor=white" alt="Built with Gemini" />
  <img src="https://img.shields.io/badge/PowerShell-5.1%20%7C%207+-5391FE?style=for-the-badge&logo=powershell&logoColor=white" alt="PowerShell 5.1 | 7+" />
  <img src="https://img.shields.io/badge/Platform-Windows-0078D6?style=for-the-badge&logo=windows&logoColor=white" alt="Windows" />
  <img src="https://img.shields.io/badge/Hardware-MSX1%20%7C%20Z80A%20%7C%20TMS9918A-21C842?style=for-the-badge" alt="MSX1 Z80A TMS9918A" />
</p>

Emulador funcional d'**MSX1** contingut en un **únic fitxer `.ps1`** sense dependències externes. Combina la gestió d'interfície, detecció heurística de *mappers*, validació de BIOS i control d'entrada en **PowerShell** amb un nucli d'emulació compilat al vol via `.NET` (`Add-Type`) per assolir **60 FPS reals** amb àudio PCM en temps real.

---

## Característiques principals

| Component | Especificació emulada |
| :--- | :--- |
| **CPU** | **Zilog Z80A** a 3,58 MHz (joc d'instruccions complet: base, prefixos `CB`, `DD`, `FD`, `DDCB`, `FDCB`, `ED`, `DAA`, `HALT` i interrupcions IM 1). |
| **Vídeo (VDP)** | **TMS9918A** (256×192, paleta oficial de 16 colors, 16 KB VRAM). Suport per a **SCREEN 0, 1, 2 i 3**, renderitzat per *scanlines* i **32 *sprites* per maquinari** (límit de 4 per línia i detecció de col·lisions). |
| **Memòria i Eslots** | **PPI Intel 8255** (port `0xA8`) amb 4 eslots primaris: BIOS/BASIC (Eslot 0), Cartutx ROM (Eslot 1) i **64 KB de RAM** (Eslot 3). |
| **MegaROM Mappers** | Detecció automàtica i selecció manual per a **Plain** (8–64 KB), **Konami** (8 KB), **Konami SCC** (8 KB), **ASCII8** (8 KB) i **ASCII16** (16 KB). |
| **Àudio PCM** | Sortida en temps real (44,1 kHz, 16 bits) via **`winmm.dll` (`waveOut`)**: xip **PSG AY-3-8910** (3 canals quadrats, soroll LFSR de 17 bits, 16 envolupants), **Konami SCC** (5 canals *wavetable* K051649) i clic de teclat del PPI (`0xAA`). |
| **Entrada** | Matriu completa de teclat MSX1 (`0xAA`/`0xA9`) i suport per a **2 comandaments XInput** (`xinput1_4.dll` amb *fallback* a `1_3` i `9_1_0`) mapejats als ports de joystick del PSG. |
| **Interfície** | Finestra WinForms amb escalat nítid `NearestNeighbor` (**2x** / **3x**), **Drag & Drop** de BIOS/ROMs, control de volum/mute i bolcat d'estat a consola. |

---

## Arquitectura híbrida (PowerShell + .NET)

El projecte manté tot el codi en un sol script autònom (`msx1-emu.ps1`) repartint responsabilitats:

* **Capa PowerShell:** resolució i validació de signatures de BIOS MSX1 (vectors `0xC3` a `0x0041/0x0044/0x0047`), càrrega automàtica de **C-BIOS**, anàlisi heurística de *mappers* de MegaROM (`Detect-MsxMapper`), gestió de la finestra WinForms, menús, *drag-and-drop*, mapatge del teclat i sincronització del bucle principal.
* **Nucli `.NET` (C# 5.0 via `Add-Type`):** bucle calent de la CPU Z80A, renderitzador per *scanlines* del TMS9918A, commutació de bancs de memòria, sintetitzadors PSG + SCC, *ring buffer* d'àudio `waveOut` i pont XInput. Compatible tant amb **Windows PowerShell 5.1** com amb **PowerShell 7+**.

---

## Requisits

* **Windows 10 / 11** (x64 o x86).
* **Windows PowerShell 5.1** o **PowerShell 7+**.
* Una ROM de **BIOS MSX1** de 32 KB (per exemple `MSX.ROM`, BIOS oficial d'un equip MSX1 o **C-BIOS** amb `cbios_main_msx1.rom` i `cbios_logo_msx1.rom`).

> **Nota legal:** Aquest repositori no inclou cap fitxer de BIOS ni ROMs comercials de jocs. L'usuari ha de proporcionar les seves pròpies còpies o utilitzar **C-BIOS** (codi obert).

---

## Ús

### 1. Arrencada automàtica (BIOS a la mateixa carpeta)
Col·loca una BIOS MSX1 vàlida (`.rom`) al mateix directori que `msx1-emu.ps1` i executa:

```powershell
.\msx1-emu.ps1
```

L'script escaneja automàticament `$PSScriptRoot`, valida que el fitxer tingui capçalera de BIOS MSX1 i, si utilitzes C-BIOS, carrega també `cbios_logo_msx1.rom` si el troba al costat.

### 2. Arrencada amb paràmetres CLI

```powershell
# Especificant BIOS i cartutx ROM
.\msx1-emu.ps1 -BiosPath ".\MSX.ROM" -RomPath ".\Knightmare.rom"

# Carregant només un cartutx (detecció automàtica de BIOS al directori de l'script)
.\msx1-emu.ps1 -RomPath ".\Nemesis2.rom"
```

### 3. Drag & Drop i Menús
* **Arrossegar i deixar anar:** arrossega qualsevol fitxer `.rom` sobre la finestra; l'emulador distingeix automàticament si es tracta d'una BIOS o d'un cartutx i reinicia la màquina.
* **Menú `Mapper`:** per defecte està en mode **Automàtic**, però permet forçar manualment *Plain*, *Konami*, *Konami SCC*, *ASCII8* o *ASCII16* al vol.
* **Menú `Màquina`:** inclou *Reset*, *Pausa*, canvi d'escala (**2x** / **3x**) i bolcat dels registres de CPU, bancs del *mapper* i estat dels joysticks a la consola.

---

## Controls

### Comandament XInput (Ports 1 i 2)

| Control XInput | Funció MSX1 (PSG Reg 14) |
| :--- | :--- |
| **D-Pad / Stick esquerre** | Direccions (Amunt, Avall, Esquerra, Dreta) |
| **Botó `A` o `X`** | Trigger A (Disparar / Botó 1) |
| **Botó `B` o `Y`** | Trigger B (Botó 2) |

### Teclat (PPI 8255)
Mapeig directe de les tecles alfanumèriques, cursors, `Espai`, `Enter`, `Backspace`, `Esc`, `Tab`, `Shift`, `Ctrl`, `Alt` (`GRAPH`), `Caps Lock`, `Pause` (`STOP`) i `F1–F5`.

---

## Proves ràpides en MSX-BASIC

Un cop carregada la pantalla blava d'**MSX-BASIC**, pots verificar el so PSG i els comandaments XInput:

```basic
' Prova de melodia polifònica a 3 canals (PSG AY-3-8910)
PLAY "O4L8CDEFGABO5C", "O3L4CEG", "O5S1M3000C"

' Prova d'efecte de soroll i envolupant per registres directes
SOUND 6,15: SOUND 7,55: SOUND 8,16: SOUND 12,40: SOUND 13,0

' Prova de joystick XInput (Port 1: direccions 1-8 i botons A/B)
10 PRINT STICK(1); STRIG(1); STRIG(3) : GOTO 10
```

---

## Possibles millores futures

* *Save states* (serialització completa de RAM, VRAM, registres Z80/VDP/PSG i estat del *mapper*).
* Suport natiu *Per-Monitor V2 DPI Awareness*.
* Càrrega de cintes (`.cas`) i disquets (`.dsk` / controlador WD2793).
* Suport per a *subslots* (eslots secundaris a `0xFFFF`).

---

## Crèdits

<p align="left">
  <img src="https://img.shields.io/badge/AI%20Co--Author-Google%20Gemini-4285F4?style=flat-square&logo=googlegemini&logoColor=white" alt="AI Co-Author Google Gemini" />
</p>

Desenvolupat i documentat de manera iterativa amb l'assistència de **Google Gemini**.
