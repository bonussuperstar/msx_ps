# Postmortem — MSX1 PowerShell Emulator

<p align="left">
  <img src="https://img.shields.io/badge/Docs%20assisted%20by-Google%20Gemini-8E75B2?style=flat-square&logo=googlegemini&logoColor=white" alt="Docs assisted by Google Gemini" />
  <img src="https://img.shields.io/badge/Status-Living%20Document-D4C154?style=flat-square" alt="Living Document" />
</p>

Document de seguiment tècnic que recull els reptes trobats durant el desenvolupament iteratiu de `msx1-emu.ps1`, les causes arrel, les solucions aplicades i un registre viu de compatibilitat per a proves futures.

---

## 1. Resum executiu

El projecte va néixer amb l'objectiu de comprovar fins on es podia portar un emulador d'MSX1 en un sol fitxer `.ps1`. Les primeres iteracions en PowerShell pur van validar el disseny modular (eslots, Z80 i VDP), però van exposar els límits reals de l'intèrpret de PowerShell 5.1 en bucles de milions de cicles. El pas a una arquitectura híbrida (**PowerShell per a la capa de gestió + C# 5.0 via `Add-Type` per al nucli calent**) va permetre assolir **60 FPS sostinguts** amb àudio PCM PSG/SCC i suport de MegaROMs.

---

## 2. Cronologia d'incidències i solucions aplicades

### Incidència 1: Pantalla negra durant l'arrencada de la BIOS (PowerShell pur)
* **Símptoma:** L'emulador s'obria, el bucle corria, però la finestra romania completament negra indefinidament.
* **Causes arrel:**
  1. Faltaven instruccions crítiques del prefix `0xED` que fa servir la BIOS MSX1 (`OUT (C), r`, `OUTI` per bolcar la font a VRAM i `SBC HL, HL` per a l'escaneig de RAM).
  2. La BIOS real executa ~2,5–3 milions de cicles abans d'activar el bit 6 de `VdpRegs[1]` (pantalla ON). En PowerShell 5.1 pur (~0,9 FPS), això traduïa l'arrencada en gairebé 3 minuts d'espera.
  3. Els eslots ROM buits retornaven `0x00` en lloc de `0xFF` (bus flotant), confonent les rutines de detecció de memòria.
* **Solució:** Implementació completa del prefix `0xED`, inicialització del bus flotant a `0xFF` i migració del bucle Z80/VDP a `Msx1CoreV2` compilat en memòria.

### Incidència 2: Excepció `[Array]::Fill()` a Windows PowerShell 5.1
* **Símptoma:** Error en temps d'execució `MethodNotFound` al final del primer fotograma, congelant la finestra WinForms abans del primer `DoEvents()`.
* **Causa arrel:** `[Array]::Fill()` es va introduir a .NET Core 2.0 (PowerShell 7), però no existeix al .NET Framework 4.x que utilitza Windows PowerShell 5.1.
* **Solució:** Substitució de qualsevol API exclusiva de .NET Core per bucles estàndard i sintaxi compatible amb **C# 5.0 / .NET 4.x**, garantint execució idèntica a PS 5.1 i PS 7+.

### Incidència 3: Detecció errònia de fitxers `.rom` com a BIOS
* **Símptoma:** La telemetria mostrava `PC` executant bytes intermedis de la taula de vectors (`0x0088`, `0x008B`) amb `SP=0x0000` i `A8=0x00`.
* **Causa arrel:** La cerca automàtica de `.rom` a `$PSScriptRoot` podia agafar un cartutx de joc o una Sub-ROM en lloc de la BIOS principal de 32 KB.
* **Solució:** Creació de `Test-Msx1BiosFile` per verificar la presència dels vectors `0xC3` (`JP`) a `0x0041`, `0x0044` i `0x0047`, i càrrega automàtica de `cbios_logo_msx1.rom` quan es detecta C-BIOS.

### Incidència 4: Transparència del Color 0 i màscares de SCREEN 2
* **Símptoma:** Fons negre en comptes del blau MSX clàssic i gràfics corruptes en mostrar el logotip d'arrencada en SCREEN 2.
* **Causa arrel:** Al TMS9918A el color índex `0` és transparent (mostra el color de fons de `VdpRegs[7]`), no negre absolut. A més, les màscares de banc de SCREEN 2 s'han d'aplicar sobre l'índex complet de 10 bits `(bank << 8) | charCode`.
* **Solució:** Correcció del càlcul de `fullIdx` i substitució de l'índex `0` pel color de fons tant a SCREEN 1, 2 i 3 com als *sprites*.

### Incidència 5: Estabilitat de `waveOut` en arquitectura x64/x86
* **Símptoma potencial:** Corrupció de memòria o tancaments sobtats en cridar `winmm.dll` des de .NET gestionat.
* **Mesura preventiva aplicada:** Ús d'alineació natural (`LayoutKind.Sequential` sense `Pack = 1`) a `WAVEHDR`, fixació dels *buffers* PCM amb `GCHandleType.Pinned`, reserva no gestionada amb `AllocHGlobal` i neteja garantida dins un bloc `try / finally` en tancar la finestra.

---

## 3. Limitacions conegudes (estat actual)

| Àrea | Limitació | Impacte |
| :--- | :--- | :--- |
| **Memòria** | Sense suport de *subslots* (registre `0xFFFF`). | Cartutxos o màquines que depenen d'eslots expandits no es detecten. |
| **VDP / CPU** | Temporització per *scanline* (228 cicles) i no *cycle-exact*. | Efectes *raster* molt agressius o demos modernes poden presentar lleugers *glitches*. |
| **Emmagatzematge** | Sense suport de cintes (`.cas`) ni disquetera (`.dsk` / WD2793). | Només es poden carregar cartutxos `.rom` i programes en MSX-BASIC. |
| **Àudio** | Sense expansió FM-PAC (YM2413) ni SCC+. | Els jocs amb música FM fan *fallback* automàtic al PSG. |
| **Interfície** | Sense *Per-Monitor V2 DPI Awareness* ni *save states*. | A pantalles HiDPI WinForms pot escalar els menús; no es pot desar partida. |

---

## 4. Plantilla de registre de proves (Compatibilitat de jocs)

> Afegeix aquí els títols provats per documentar regressions i casos límit abans de tancar el postmortem definitiu.

| Data | Títol / ROM | Mida | Mapper | Vídeo | Àudio (PSG/SCC) | XInput | Estat / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `2026-12-XX` | *MSX1 BIOS + MSX-BASIC* | 32 KB | Plain | OK | OK | OK | *Arrencada, `PLAY`, `SOUND`, `STICK(1)`* |
| `2026-12-XX` | *(Exemple: Knightmare)* | 32 KB | Plain | — | — | — | *Pendent de prova* |
| `2026-12-XX` | *(Exemple: Nemesis 2)* | 128 KB | Konami SCC | — | — | — | *Pendent de prova* |
| `2026-12-XX` | *(Exemple: Penguin Adventure)* | 128 KB | Konami | — | — | — | *Pendent de prova* |
| `2026-12-XX` | *(Exemple: R-Type)* | 384 KB | ASCII16 | — | — | — | *Pendent de prova* |

---

## 5. Notes per a futures incidències (Plantilla)

```markdown
### Incidència X: [Títol curt del problema]
* **Data / Versió:** YYYY-MM-DD
* **ROM / Escenari:** [Nom de la ROM o acció que reprodueix el error]
* **Símptoma:** [Què es veu o se sent exactament]
* **Diagnòstic (Dump CPU/VDP/Mapper):** [Valors de PC, A8, Bancs, R1, etc.]
* **Causa arrel:** [Explicació tècnica]
* **Solució aplicada:** [Canvi fet al codi i verificació]
```

---

## 6. Lliçons apreses

* **Validar les dades d'entrada abans d'emular estalvia hores de depuració:** Una comprovació de 3 bytes de signatura de BIOS va eliminar el dubte de si el problema era al Z80 o al fitxer carregat.
* **La compatibilitat amb PowerShell 5.1 s'ha de dissenyar des de la línia 1:** Evitar característiques de C# 6+ i APIs de .NET Core dins el bloc `Add-Type` garanteix que l'script funcioni sense instal·lar res en qualsevol Windows.
* **El *debugging* integrat a la GUI (`Bolcar estat a consola`) és indispensable:** Poder inspeccionar `PC`, `PortA8`, els bancs del *mapper* i `JoyState` en calent accelera dràsticament la detecció de *bugs* en jocs reals.
