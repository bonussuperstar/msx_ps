#Requires -Version 5.1
<#
.SYNOPSIS
    Emulador d'MSX1 (Z80A + TMS9918A + PSG AY-3-8910 + Konami SCC + Mappers + XInput
    + Depurador Z80 + Visor Hexadecimal + Inspector VDP) en PowerShell i .NET.
    Codi generat amb assistència de Gemini.
#>
param(
    [string]$BiosPath = "",
    [string]$RomPath  = ""
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ============================================================================
# 1. NUCLI COMPILAT .NET: Z80A + TMS9918A + PSG + KONAMI SCC + MAPPERS + DEV FASE 1-2
#    Compatible amb C# 5.0 (Windows PowerShell 5.1 i PowerShell 7+)
# ============================================================================
$csCode = @'
using System;
using System.Runtime.InteropServices;
using System.Threading;

public class XInputBridgeV4
{
    [StructLayout(LayoutKind.Sequential)]
    private struct XINPUT_GAMEPAD
    {
        public ushort wButtons;
        public byte   bLeftTrigger;
        public byte   bRightTrigger;
        public short  sThumbLX;
        public short  sThumbLY;
        public short  sThumbRX;
        public short  sThumbRY;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct XINPUT_STATE
    {
        public uint dwPacketNumber;
        public XINPUT_GAMEPAD Gamepad;
    }

    [DllImport("xinput1_4.dll", EntryPoint = "XInputGetState")]
    private static extern uint XInputGetState14(uint dwUserIndex, out XINPUT_STATE pState);
    [DllImport("xinput1_3.dll", EntryPoint = "XInputGetState")]
    private static extern uint XInputGetState13(uint dwUserIndex, out XINPUT_STATE pState);
    [DllImport("xinput9_1_0.dll", EntryPoint = "XInputGetState")]
    private static extern uint XInputGetState91(uint dwUserIndex, out XINPUT_STATE pState);

    private static int dllVersion = -1;
    private const short Deadzone = 7849;

    private static uint GetStateSafe(uint index, out XINPUT_STATE state)
    {
        state = new XINPUT_STATE();
        if (dllVersion == 0) return 1167;

        if (dllVersion == -1)
        {
            try { uint r = XInputGetState14(index, out state); dllVersion = 14; return r; } catch (DllNotFoundException) {}
            try { uint r = XInputGetState13(index, out state); dllVersion = 13; return r; } catch (DllNotFoundException) {}
            try { uint r = XInputGetState91(index, out state); dllVersion = 91; return r; } catch (DllNotFoundException) {}
            dllVersion = 0;
            return 1167;
        }

        if (dllVersion == 14) return XInputGetState14(index, out state);
        if (dllVersion == 13) return XInputGetState13(index, out state);
        return XInputGetState91(index, out state);
    }

    public static int Poll(byte[] joyState)
    {
        int connected = 0;
        for (uint i = 0; i < 2; i++)
        {
            XINPUT_STATE st;
            if (GetStateSafe(i, out st) == 0)
            {
                connected++;
                int mask = 0xFF;
                ushort btn = st.Gamepad.wButtons;
                if ((btn & 0x0001) != 0 || st.Gamepad.sThumbLY >  Deadzone) mask &= ~0x01;
                if ((btn & 0x0002) != 0 || st.Gamepad.sThumbLY < -Deadzone) mask &= ~0x02;
                if ((btn & 0x0004) != 0 || st.Gamepad.sThumbLX < -Deadzone) mask &= ~0x04;
                if ((btn & 0x0008) != 0 || st.Gamepad.sThumbLX >  Deadzone) mask &= ~0x08;
                if ((btn & 0x5000) != 0) mask &= ~0x10;
                if ((btn & 0xA000) != 0) mask &= ~0x20;
                joyState[i] = (byte)mask;
            }
            else
            {
                joyState[i] = 0xFF;
            }
        }
        return connected;
    }
}

public class WaveOutPlayerV4 : IDisposable
{
    private const uint WAVE_MAPPER = 0xFFFFFFFF;
    private const ushort WAVE_FORMAT_PCM = 1;
    private const uint WHDR_DONE = 0x00000001;
    private const uint WHDR_PREPARED = 0x00000002;

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct WAVEFORMATEX
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint   nSamplesPerSec;
        public uint   nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WAVEHDR
    {
        public IntPtr lpData;
        public uint   dwBufferLength;
        public uint   dwBytesRecorded;
        public IntPtr dwUser;
        public uint   dwFlags;
        public uint   dwLoops;
        public IntPtr lpNext;
        public IntPtr reserved;
    }

    [DllImport("winmm.dll")]
    private static extern int waveOutOpen(out IntPtr hWaveOut, uint uDeviceID, ref WAVEFORMATEX lpFormat, IntPtr dwCallback, IntPtr dwInstance, uint fdwOpen);
    [DllImport("winmm.dll")]
    private static extern int waveOutPrepareHeader(IntPtr hWaveOut, IntPtr lpWaveOutHdr, int uSize);
    [DllImport("winmm.dll")]
    private static extern int waveOutUnprepareHeader(IntPtr hWaveOut, IntPtr lpWaveOutHdr, int uSize);
    [DllImport("winmm.dll")]
    private static extern int waveOutWrite(IntPtr hWaveOut, IntPtr lpWaveOutHdr, int uSize);
    [DllImport("winmm.dll")]
    private static extern int waveOutReset(IntPtr hWaveOut);
    [DllImport("winmm.dll")]
    private static extern int waveOutClose(IntPtr hWaveOut);

    private const int BufferCount = 6;
    private const int MaxSamplesPerBuf = 2048;

    private IntPtr hWaveOut = IntPtr.Zero;
    private short[][] buffers;
    private GCHandle[] dataHandles;
    private IntPtr[] hdrPtrs;
    private bool[] inUse;
    private int hdrSize;
    private int nextSlot = 0;

    public bool IsOpen { get; private set; }
    public int LastError { get; private set; }

    public WaveOutPlayerV4(int sampleRate)
    {
        hdrSize = Marshal.SizeOf(typeof(WAVEHDR));
        WAVEFORMATEX fmt = new WAVEFORMATEX();
        fmt.wFormatTag = WAVE_FORMAT_PCM;
        fmt.nChannels = 1;
        fmt.nSamplesPerSec = (uint)sampleRate;
        fmt.wBitsPerSample = 16;
        fmt.nBlockAlign = 2;
        fmt.nAvgBytesPerSec = (uint)(sampleRate * 2);
        fmt.cbSize = 0;

        IntPtr handle;
        LastError = waveOutOpen(out handle, WAVE_MAPPER, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
        if (LastError != 0) { IsOpen = false; return; }

        hWaveOut = handle;
        buffers = new short[BufferCount][];
        dataHandles = new GCHandle[BufferCount];
        hdrPtrs = new IntPtr[BufferCount];
        inUse = new bool[BufferCount];

        for (int i = 0; i < BufferCount; i++)
        {
            buffers[i] = new short[MaxSamplesPerBuf];
            dataHandles[i] = GCHandle.Alloc(buffers[i], GCHandleType.Pinned);
            hdrPtrs[i] = Marshal.AllocHGlobal(hdrSize);
            inUse[i] = false;
        }
        IsOpen = true;
    }

    public int GetQueuedCount()
    {
        if (!IsOpen) return 0;
        int queued = 0;
        for (int i = 0; i < BufferCount; i++)
        {
            if (inUse[i])
            {
                WAVEHDR h = (WAVEHDR)Marshal.PtrToStructure(hdrPtrs[i], typeof(WAVEHDR));
                if ((h.dwFlags & WHDR_DONE) == 0) queued++;
            }
        }
        return queued;
    }

    public void Submit(short[] samples, int count)
    {
        if (!IsOpen || count <= 0) return;
        if (count > MaxSamplesPerBuf) count = MaxSamplesPerBuf;

        int slot = -1;
        for (int attempt = 0; attempt < 20; attempt++)
        {
            for (int i = 0; i < BufferCount; i++)
            {
                int idx = (nextSlot + i) % BufferCount;
                if (!inUse[idx]) { slot = idx; break; }
                WAVEHDR h = (WAVEHDR)Marshal.PtrToStructure(hdrPtrs[idx], typeof(WAVEHDR));
                if ((h.dwFlags & WHDR_DONE) != 0)
                {
                    if ((h.dwFlags & WHDR_PREPARED) != 0)
                        waveOutUnprepareHeader(hWaveOut, hdrPtrs[idx], hdrSize);
                    inUse[idx] = false;
                    slot = idx;
                    break;
                }
            }
            if (slot >= 0) break;
            Thread.Sleep(1);
        }

        if (slot < 0) return;
        Array.Copy(samples, 0, buffers[slot], 0, count);

        WAVEHDR hdr = new WAVEHDR();
        hdr.lpData = dataHandles[slot].AddrOfPinnedObject();
        hdr.dwBufferLength = (uint)(count * 2);
        hdr.dwFlags = 0;
        Marshal.StructureToPtr(hdr, hdrPtrs[slot], false);

        if (waveOutPrepareHeader(hWaveOut, hdrPtrs[slot], hdrSize) == 0)
        {
            if (waveOutWrite(hWaveOut, hdrPtrs[slot], hdrSize) == 0)
            {
                inUse[slot] = true;
                nextSlot = (slot + 1) % BufferCount;
            }
            else
            {
                waveOutUnprepareHeader(hWaveOut, hdrPtrs[slot], hdrSize);
            }
        }
    }

    public void ResetQueue()
    {
        if (!IsOpen) return;
        waveOutReset(hWaveOut);
        for (int i = 0; i < BufferCount; i++)
        {
            if (inUse[i])
            {
                waveOutUnprepareHeader(hWaveOut, hdrPtrs[i], hdrSize);
                inUse[i] = false;
            }
        }
    }

    public void Dispose()
    {
        if (!IsOpen) return;
        IsOpen = false;
        waveOutReset(hWaveOut);
        for (int i = 0; i < BufferCount; i++)
        {
            if (inUse[i]) waveOutUnprepareHeader(hWaveOut, hdrPtrs[i], hdrSize);
            if (hdrPtrs[i] != IntPtr.Zero) Marshal.FreeHGlobal(hdrPtrs[i]);
            if (dataHandles[i].IsAllocated) dataHandles[i].Free();
        }
        waveOutClose(hWaveOut);
        hWaveOut = IntPtr.Zero;
    }
}

public class Msx1CoreV4
{
    public const int SampleRate = 44100;
    private const double CpuClockHz = 3579545.0;
    private const double CyclesPerSample = CpuClockHz / SampleRate;

    // 4 eslots primaris x 8 blocs de 8 KB
    private byte[][][] Slots8;
    private byte[][] ActiveRead8;
    public int PortA8;

    // Mappers de cartutx (0=Plain, 1=Konami, 2=KonamiSCC, 3=ASCII8, 4=ASCII16)
    public int CartMapper = 0;
    private byte[][] CartBanks;
    public int CartBankCount = 0;
    public int[] MapperBanks = new int[4];

    // Xip de so Konami SCC (K051649)
    public bool SccActive = false;
    private byte[] SccWave = new byte[128];
    private int[] SccFreq = new int[5];
    private int[] SccVol = new int[5];
    private int SccEnable = 0;
    private int[] SccCount = new int[5];
    private int[] SccPos = new int[5];

    // Teclat (PPI 8255) i Joysticks (PSG Reg 14/15)
    public int PortAA;
    public byte[] KeyMatrix;
    public byte[] JoyState;

    // PSG AY-3-8910
    private int PsgLatch;
    public byte[] PsgRegs;
    private int[] ToneCount = new int[3];
    private bool[] ToneOut = new bool[3];
    private int NoiseCount = 0;
    private int NoiseLfsr = 1;
    private bool NoiseOut = false;
    private int EnvCount = 0;
    private int EnvStep = 0;
    private int EnvLevel = 0;
    private bool EnvContinue = false;
    private bool EnvAttack = false;
    private bool EnvAlt = false;
    private bool EnvHold = false;
    private bool EnvHolding = true;
    private int PsgCycleAccum = 0;
    private bool PsgHalfTick = false;

    // Mesclador PCM
    private double SampleCycleAccum = 0.0;
    private double HpPrevIn = 0.0;
    private double HpPrevOut = 0.0;
    public short[] AudioBuffer = new short[2048];
    public int AudioSamples = 0;
    public bool AudioMuted = false;
    public double AudioVolume = 0.75;

    private static readonly int[] PsgVolTable = new int[] {
        0, 75, 106, 150, 212, 300, 424, 600,
        849, 1200, 1697, 2400, 3394, 4800, 6788, 8200
    };

    // VDP TMS9918A
    public byte[] VRAM;
    public byte[] VdpRegs;
    public int VdpStatus;
    private int VdpAddr;
    private bool VdpLatch;
    private int VdpFirstByte;
    private int VdpReadBuffer;
    public int[] FrameBuffer;
    private bool[] SpriteMask;
    public bool[] SpriteDropped = new bool[32];

    // Buffers reutilitzables per a l'Inspector VDP (Fase 2)
    public int[] PatternBuffer = new int[256 * 192];
    public int[] NameTableBuffer = new int[256 * 192];
    public int[] SpriteAtlasBuffer = new int[128 * 64];

    private static readonly int[] Palette = new int[] {
        0x000000, 0x000000, 0x21C842, 0x5EDC78,
        0x5455ED, 0x7D76FC, 0xD4524D, 0x42EBF5,
        0xFC5554, 0xFF7978, 0xD4C154, 0xE6CE80,
        0x21B03B, 0xC95BBA, 0xCCCCCC, 0xFFFFFF
    };

    // Registres Z80A
    public int A, F, B, C, D, E, H, L;
    public int A2, F2, B2, C2, D2, E2, H2, L2;
    public int IX, IY, SP, PC, I, R;
    public bool IFF1, IFF2, Halted;
    private bool EiDelay;
    public long TotalCycles;
    public int CurrentScanline;
    public int ScanlineCycles;
    private int Cycles;

    // Depurador Fase 1
    public bool DebugEnabled = false;
    public bool[] Breakpoints = new bool[65536];
    public int[] BreakpointBanks = new int[65536];
    public int BreakpointCount = 0;
    public int TempBreakAddr = -1;
    public bool SkipFirstBreak = false;
    public bool BreakpointHit = false;
    public bool TempBreakHit = false;
    public int LastBreakAddr = -1;

    private static readonly byte[] SZP = new byte[256];

    static Msx1CoreV4()
    {
        for (int i = 0; i < 256; i++)
        {
            int bits = 0;
            for (int b = 0; b < 8; b++) if ((i & (1 << b)) != 0) bits++;
            byte p = (bits % 2 == 0) ? (byte)0x04 : (byte)0x00;
            byte s = (byte)(i & 0x80);
            byte z = (i == 0) ? (byte)0x40 : (byte)0x00;
            SZP[i] = (byte)(s | z | p);
        }
    }

    public Msx1CoreV4()
    {
        Slots8 = new byte[4][][];
        for (int s = 0; s < 4; s++)
        {
            Slots8[s] = new byte[8][];
            for (int b = 0; b < 8; b++)
            {
                Slots8[s][b] = new byte[8192];
                if (s < 3) FillBytes(Slots8[s][b], 0xFF);
            }
        }
        ActiveRead8 = new byte[8][];
        KeyMatrix = new byte[11];
        JoyState = new byte[] { 0xFF, 0xFF };
        PsgRegs = new byte[16];
        VRAM = new byte[16384];
        VdpRegs = new byte[8];
        FrameBuffer = new int[256 * 192];
        SpriteMask = new bool[256];
        for (int i = 0; i < 65536; i++) BreakpointBanks[i] = -1;
        Reset();
    }

    private static void FillBytes(byte[] arr, byte val)
    {
        for (int i = 0; i < arr.Length; i++) arr[i] = val;
    }

    private void ResetMapperState()
    {
        SccActive = false;
        FillBytes(SccWave, 0x00);
        for (int i = 0; i < 5; i++) { SccFreq[i] = 0; SccVol[i] = 0; SccCount[i] = 0; SccPos[i] = 0; }
        SccEnable = 0;

        if (CartMapper == 0 || CartBankCount <= 0)
        {
            MapperBanks[0] = MapperBanks[1] = MapperBanks[2] = MapperBanks[3] = 0;
        }
        else if (CartMapper == 1 || CartMapper == 2)
        {
            MapperBanks[0] = 0;
            MapperBanks[1] = 1 % CartBankCount;
            MapperBanks[2] = 2 % CartBankCount;
            MapperBanks[3] = 3 % CartBankCount;
        }
        else if (CartMapper == 3)
        {
            MapperBanks[0] = MapperBanks[1] = MapperBanks[2] = MapperBanks[3] = 0;
        }
        else if (CartMapper == 4)
        {
            MapperBanks[0] = 0;
            MapperBanks[1] = 1 % CartBankCount;
            MapperBanks[2] = 0;
            MapperBanks[3] = 1 % CartBankCount;
        }
    }

    public void Reset()
    {
        for (int b = 0; b < 8; b++) FillBytes(Slots8[3][b], 0x00);
        FillBytes(VRAM, 0x00);
        FillBytes(VdpRegs, 0x00);
        FillBytes(PsgRegs, 0x00);
        PsgRegs[7] = 0x3F;
        PsgRegs[14] = 0xFF;
        PsgRegs[15] = 0xFF;
        for (int i = 0; i < 11; i++) KeyMatrix[i] = 0xFF;
        for (int i = 0; i < FrameBuffer.Length; i++) FrameBuffer[i] = 0;
        for (int i = 0; i < 32; i++) SpriteDropped[i] = false;

        for (int i = 0; i < 3; i++) { ToneCount[i] = 0; ToneOut[i] = false; }
        NoiseCount = 0; NoiseLfsr = 1; NoiseOut = false;
        EnvCount = 0; EnvStep = 0; EnvLevel = 0; EnvHolding = true;
        PsgCycleAccum = 0; PsgHalfTick = false;
        SampleCycleAccum = 0.0; HpPrevIn = 0.0; HpPrevOut = 0.0;
        AudioSamples = 0;

        ResetMapperState();

        VdpStatus = 0; VdpAddr = 0; VdpLatch = false; VdpFirstByte = 0; VdpReadBuffer = 0;
        PsgLatch = 0; PortAA = 0;
        SetPortA8(0x00);

        A = F = B = C = D = E = H = L = 0;
        A2 = F2 = B2 = C2 = D2 = E2 = H2 = L2 = 0;
        IX = IY = I = R = 0;
        PC = 0x0000; SP = 0xF380;
        IFF1 = IFF2 = Halted = EiDelay = false;
        Cycles = 0; TotalCycles = 0;
        CurrentScanline = 0; ScanlineCycles = 0;

        TempBreakAddr = -1;
        SkipFirstBreak = false;
        BreakpointHit = false;
        TempBreakHit = false;
        LastBreakAddr = -1;
    }

    // ==================== API DE DEPURACIÓ (FASE 1) ====================
    public int PeekMem(int addr)
    {
        addr &= 0xFFFF;
        if (SccActive && addr >= 0x9800 && addr <= 0x9FFF && ((PortA8 >> 4) & 3) == 1)
            return ReadScc(addr);
        return ActiveRead8[addr >> 13][addr & 0x1FFF];
    }

    public int GetBankForAddr(int addr)
    {
        addr &= 0xFFFF;
        int page = addr >> 14;
        int slot = (PortA8 >> (page * 2)) & 3;
        if (slot == 1 && CartMapper != 0 && (page == 1 || page == 2))
            return MapperBanks[(addr - 0x4000) >> 13];
        return -1;
    }

    public void SetBreakpoint(int addr, int bank)
    {
        addr &= 0xFFFF;
        if (!Breakpoints[addr]) BreakpointCount++;
        Breakpoints[addr] = true;
        BreakpointBanks[addr] = bank;
        DebugEnabled = (BreakpointCount > 0);
    }

    public void ClearBreakpoint(int addr)
    {
        addr &= 0xFFFF;
        if (Breakpoints[addr]) BreakpointCount--;
        Breakpoints[addr] = false;
        BreakpointBanks[addr] = -1;
        DebugEnabled = (BreakpointCount > 0);
    }

    public void ClearAllBreakpoints()
    {
        for (int i = 0; i < 65536; i++)
        {
            Breakpoints[i] = false;
            BreakpointBanks[i] = -1;
        }
        BreakpointCount = 0;
        TempBreakAddr = -1;
        DebugEnabled = false;
    }

    public int[] GetBreakpointAddresses()
    {
        int[] list = new int[BreakpointCount];
        int idx = 0;
        for (int i = 0; i < 65536 && idx < BreakpointCount; i++)
        {
            if (Breakpoints[i]) list[idx++] = i;
        }
        return list;
    }

    private bool CheckBreakpointHit(int pc)
    {
        if (TempBreakAddr == pc) return true;
        if (!Breakpoints[pc]) return false;
        int reqBank = BreakpointBanks[pc];
        if (reqBank < 0) return true;
        return GetBankForAddr(pc) == reqBank;
    }

    public int GetStepOverTarget(int addr)
    {
        int op = PeekMem(addr);
        if (op == 0xCD || (op & 0xC7) == 0xC4) return (addr + 3) & 0xFFFF;
        if ((op & 0xC7) == 0xC7) return (addr + 1) & 0xFFFF;
        if (op == 0x10) return (addr + 2) & 0xFFFF;
        if (op == 0xED)
        {
            int op2 = PeekMem((addr + 1) & 0xFFFF);
            if (op2 == 0xB0 || op2 == 0xB1 || op2 == 0xB2 || op2 == 0xB3 ||
                op2 == 0xB8 || op2 == 0xB9 || op2 == 0xBA || op2 == 0xBB)
                return (addr + 2) & 0xFFFF;
        }
        return -1;
    }

    public int StepInstruction()
    {
        long before = TotalCycles;
        AudioSamples = 0;
        BreakpointHit = false;
        TempBreakHit = false;
        TempBreakAddr = -1;
        SkipFirstBreak = false;
        AdvanceOneStep();
        return (int)(TotalCycles - before);
    }

    public bool StepFrame()
    {
        AudioSamples = 0;
        BreakpointHit = false;
        TempBreakHit = false;
        int lines = 0;
        while (lines < 262)
        {
            if (DebugEnabled || TempBreakAddr >= 0)
            {
                if (SkipFirstBreak) { SkipFirstBreak = false; }
                else if (CheckBreakpointHit(PC))
                {
                    BreakpointHit = true;
                    TempBreakHit = (TempBreakAddr == PC && !Breakpoints[PC]);
                    LastBreakAddr = PC;
                    if (TempBreakAddr == PC) TempBreakAddr = -1;
                    return true;
                }
            }
            if (AdvanceOneStep()) lines++;
        }
        return false;
    }

    // ==================== API D'INSPECTORS MEMÒRIA I VDP (FASE 2) ====================
    // Espais: 0=Z80 Lògic(64KB), 1=RAM Eslot 3(64KB), 2=VRAM(16KB), 3=Banc Cartutx(8KB), 4=BIOS(32KB)
    public int GetSpaceSize(int space)
    {
        switch (space)
        {
            case 0: return 65536;
            case 1: return 65536;
            case 2: return 16384;
            case 3: return 8192;
            case 4: return 32768;
            default: return 65536;
        }
    }

    public int GetAvailableCartBanks()
    {
        if (CartMapper != 0 && CartBankCount > 0) return CartBankCount;
        return 8; // Eslot 1 Plain: 8 blocs de 8 KB
    }

    public byte[] ReadMemoryRange(int space, int bankIndex, int startAddr, int length)
    {
        int maxSize = GetSpaceSize(space);
        if (startAddr < 0) startAddr = 0;
        if (startAddr >= maxSize) return new byte[0];
        if (startAddr + length > maxSize) length = maxSize - startAddr;
        byte[] result = new byte[length];

        for (int i = 0; i < length; i++)
        {
            int a = startAddr + i;
            switch (space)
            {
                case 0: result[i] = (byte)PeekMem(a); break;
                case 1: result[i] = Slots8[3][a >> 13][a & 0x1FFF]; break;
                case 2: result[i] = VRAM[a & 0x3FFF]; break;
                case 3:
                    if (CartMapper != 0 && CartBanks != null && CartBankCount > 0)
                    {
                        int bk = bankIndex % CartBankCount;
                        if (bk < 0) bk = 0;
                        result[i] = CartBanks[bk][a & 0x1FFF];
                    }
                    else
                    {
                        int blk = bankIndex & 7;
                        result[i] = Slots8[1][blk][a & 0x1FFF];
                    }
                    break;
                case 4: result[i] = Slots8[0][a >> 13][a & 0x1FFF]; break;
            }
        }
        return result;
    }

    public bool PokeMemory(int space, int bankIndex, int addr, byte val)
    {
        int maxSize = GetSpaceSize(space);
        if (addr < 0 || addr >= maxSize) return false;

        switch (space)
        {
            case 0: // Z80 Lògic: escriu només si la pàgina apunta a RAM (Eslot 3)
                {
                    int page = addr >> 14;
                    int slot = (PortA8 >> (page * 2)) & 3;
                    if (slot != 3) return false;
                    Slots8[3][addr >> 13][addr & 0x1FFF] = val;
                    return true;
                }
            case 1: // RAM física Eslot 3
                Slots8[3][addr >> 13][addr & 0x1FFF] = val;
                return true;
            case 2: // VRAM pura (sense alterar VdpAddr ni VdpLatch)
                VRAM[addr & 0x3FFF] = val;
                return true;
            case 3: // Pegat en calent sobre banc de cartutx en memòria
                if (CartMapper != 0 && CartBanks != null && CartBankCount > 0)
                {
                    int bk = bankIndex % CartBankCount;
                    if (bk < 0) bk = 0;
                    CartBanks[bk][addr & 0x1FFF] = val;
                    return true;
                }
                else
                {
                    Slots8[1][bankIndex & 7][addr & 0x1FFF] = val;
                    return true;
                }
            default:
                return false; // BIOS protegida contra escriptura
        }
    }

    public int GetVdpMode()
    {
        if ((VdpRegs[1] & 0x10) != 0) return 0; // SCREEN 0
        if ((VdpRegs[1] & 0x08) != 0) return 3; // SCREEN 3
        if ((VdpRegs[0] & 0x02) != 0) return 2; // SCREEN 2
        return 1;                               // SCREEN 1
    }

    public int[] GetVdpTableAddresses()
    {
        int mode = GetVdpMode();
        int nameTable = (VdpRegs[2] & 0x0F) << 10;
        int colorTable = (mode == 2) ? ((VdpRegs[3] & 0x80) << 6) : (VdpRegs[3] << 6);
        int pattTable  = (mode == 2) ? ((VdpRegs[4] & 0x04) << 11) : ((VdpRegs[4] & 0x07) << 11);
        int sat = (VdpRegs[5] & 0x7F) << 7;
        int spt = (VdpRegs[6] & 0x07) << 11;
        return new int[] { nameTable, colorTable, pattTable, sat, spt };
    }

    // Retorna [rawY, topY, sx, pat, col, earlyClock, status(0=OK,1=Ocult D0,2=Overflow>4,3=Transparent)]
    public int[] GetSpriteInfo(int idx)
    {
        int sat = (VdpRegs[5] & 0x7F) << 7;
        bool hiddenD0 = false;
        for (int i = 0; i <= idx; i++)
        {
            if (VRAM[(sat + i * 4) & 0x3FFF] == 0xD0) { hiddenD0 = true; break; }
        }

        int sy   = VRAM[(sat + idx * 4) & 0x3FFF];
        int sx   = VRAM[(sat + idx * 4 + 1) & 0x3FFF];
        int pat  = VRAM[(sat + idx * 4 + 2) & 0x3FFF];
        int attr = VRAM[(sat + idx * 4 + 3) & 0x3FFF];
        int ec   = (attr & 0x80) != 0 ? 1 : 0;
        if (ec != 0) sx -= 32;
        int col  = attr & 0x0F;
        int topY = (sy > 208 ? sy - 256 : sy) + 1;

        int status = 0;
        if (hiddenD0) status = 1;
        else if (SpriteDropped[idx]) status = 2;
        else if (col == 0) status = 3;

        return new int[] { sy, topY, sx, pat, col, ec, status };
    }

    public void RenderPatternTable(bool useColors)
    {
        int mode = GetVdpMode();
        int bgColor = Palette[VdpRegs[7] & 0x0F];
        int fgColor = Palette[(VdpRegs[7] >> 4) & 0x0F];
        int pattBase = (mode == 2) ? ((VdpRegs[4] & 0x04) << 11) : ((VdpRegs[4] & 0x07) << 11);
        int colorBase = (mode == 2) ? ((VdpRegs[3] & 0x80) << 6) : (VdpRegs[3] << 6);
        int pattMask = ((VdpRegs[4] & 0x03) << 8) | 0xFF;
        int colorMask = ((VdpRegs[3] & 0x7F) << 3) | 0x07;
        int numBanks = (mode == 2) ? 3 : 1;

        for (int i = 0; i < PatternBuffer.Length; i++) PatternBuffer[i] = 0x181A20;

        for (int bank = 0; bank < numBanks; bank++)
        {
            for (int tile = 0; tile < 256; tile++)
            {
                int col = tile & 31;
                int row = (bank * 8) + (tile >> 5);
                int fullIdx = (bank << 8) | tile;

                for (int fy = 0; fy < 8; fy++)
                {
                    int pAddr = (mode == 2)
                        ? ((pattBase + (fullIdx & pattMask) * 8 + fy) & 0x3FFF)
                        : ((pattBase + tile * 8 + fy) & 0x3FFF);
                    int bits = VRAM[pAddr];

                    int c1 = 0xE6EDF3;
                    int c0 = 0x1E222A;
                    if (useColors)
                    {
                        if (mode == 0) { c1 = fgColor; c0 = bgColor; }
                        else if (mode == 2)
                        {
                            int cb = VRAM[(colorBase + (fullIdx & colorMask) * 8 + fy) & 0x3FFF];
                            int fi = (cb >> 4) & 0x0F; int bi = cb & 0x0F;
                            c1 = (fi == 0) ? bgColor : Palette[fi];
                            c0 = (bi == 0) ? bgColor : Palette[bi];
                        }
                        else if (mode == 1)
                        {
                            int cb = VRAM[(colorBase + (tile >> 3)) & 0x3FFF];
                            int fi = (cb >> 4) & 0x0F; int bi = cb & 0x0F;
                            c1 = (fi == 0) ? bgColor : Palette[fi];
                            c0 = (bi == 0) ? bgColor : Palette[bi];
                        }
                    }

                    int dstOff = (row * 8 + fy) * 256 + (col * 8);
                    for (int px = 0; px < 8; px++)
                    {
                        PatternBuffer[dstOff + px] = ((bits & (0x80 >> px)) != 0) ? c1 : c0;
                    }
                }
            }
        }
    }

    public void RenderNameTableView()
    {
        int bgColor = Palette[VdpRegs[7] & 0x0F];
        int fgColor = Palette[(VdpRegs[7] >> 4) & 0x0F];
        int nameTable = (VdpRegs[2] & 0x0F) << 10;
        int mode = GetVdpMode();

        for (int y = 0; y < 192; y++)
        {
            int rowOff = y * 256;
            int tileRow = y >> 3;
            int fineY = y & 7;

            if (mode == 0)
            {
                int pattTable = (VdpRegs[4] & 0x07) << 11;
                for (int x = 0; x < 8; x++) NameTableBuffer[rowOff + x] = bgColor;
                for (int col = 0; col < 40; col++)
                {
                    int ch = VRAM[(nameTable + tileRow * 40 + col) & 0x3FFF];
                    int bits = VRAM[(pattTable + ch * 8 + fineY) & 0x3FFF];
                    int pxBase = rowOff + 8 + col * 6;
                    for (int px = 0; px < 6; px++)
                        NameTableBuffer[pxBase + px] = ((bits & (0x80 >> px)) != 0) ? fgColor : bgColor;
                }
                for (int x = 248; x < 256; x++) NameTableBuffer[rowOff + x] = bgColor;
            }
            else if (mode == 3)
            {
                int pattTable = (VdpRegs[4] & 0x07) << 11;
                int subRow = (y >> 2) & 7;
                for (int col = 0; col < 32; col++)
                {
                    int ch = VRAM[(nameTable + tileRow * 32 + col) & 0x3FFF];
                    int colByte = VRAM[(pattTable + ch * 8 + subRow) & 0x3FFF];
                    int cL = (colByte >> 4) & 0x0F; int cR = colByte & 0x0F;
                    int rgbL = (cL == 0) ? bgColor : Palette[cL];
                    int rgbR = (cR == 0) ? bgColor : Palette[cR];
                    int pxBase = rowOff + col * 8;
                    for (int i = 0; i < 4; i++) NameTableBuffer[pxBase + i] = rgbL;
                    for (int i = 4; i < 8; i++) NameTableBuffer[pxBase + i] = rgbR;
                }
            }
            else if (mode == 2)
            {
                int bank = (y >> 6) & 3;
                int pattBase = (VdpRegs[4] & 0x04) << 11;
                int colorBase = (VdpRegs[3] & 0x80) << 6;
                int pattMask = ((VdpRegs[4] & 0x03) << 8) | 0xFF;
                int colorMask = ((VdpRegs[3] & 0x7F) << 3) | 0x07;
                for (int col = 0; col < 32; col++)
                {
                    int ch = VRAM[(nameTable + tileRow * 32 + col) & 0x3FFF];
                    int fullIdx = (bank << 8) | ch;
                    int bits = VRAM[(pattBase + (fullIdx & pattMask) * 8 + fineY) & 0x3FFF];
                    int colByte = VRAM[(colorBase + (fullIdx & colorMask) * 8 + fineY) & 0x3FFF];
                    int fi = (colByte >> 4) & 0x0F; int bi = colByte & 0x0F;
                    int c1 = (fi == 0) ? bgColor : Palette[fi];
                    int c0 = (bi == 0) ? bgColor : Palette[bi];
                    int pxBase = rowOff + col * 8;
                    for (int px = 0; px < 8; px++)
                        NameTableBuffer[pxBase + px] = ((bits & (0x80 >> px)) != 0) ? c1 : c0;
                }
            }
            else
            {
                int colorTable = VdpRegs[3] << 6;
                int pattTable = (VdpRegs[4] & 0x07) << 11;
                for (int col = 0; col < 32; col++)
                {
                    int ch = VRAM[(nameTable + tileRow * 32 + col) & 0x3FFF];
                    int bits = VRAM[(pattTable + ch * 8 + fineY) & 0x3FFF];
                    int colByte = VRAM[(colorTable + (ch >> 3)) & 0x3FFF];
                    int fi = (colByte >> 4) & 0x0F; int bi = colByte & 0x0F;
                    int c1 = (fi == 0) ? bgColor : Palette[fi];
                    int c0 = (bi == 0) ? bgColor : Palette[bi];
                    int pxBase = rowOff + col * 8;
                    for (int px = 0; px < 8; px++)
                        NameTableBuffer[pxBase + px] = ((bits & (0x80 >> px)) != 0) ? c1 : c0;
                }
            }
        }
    }

    public void RenderSpritesPreview()
    {
        int sat = (VdpRegs[5] & 0x7F) << 7;
        int spt = (VdpRegs[6] & 0x07) << 11;
        bool size16 = (VdpRegs[1] & 0x02) != 0;
        int dim = size16 ? 16 : 8;
        int pad = size16 ? 0 : 4;

        // Fons d'escaquer 128x64 (8x4 cel·les de 16x16)
        for (int y = 0; y < 64; y++)
        {
            for (int x = 0; x < 128; x++)
            {
                bool checker = (((x >> 2) + (y >> 2)) & 1) == 0;
                SpriteAtlasBuffer[y * 128 + x] = checker ? 0x1D2129 : 0x262C36;
            }
        }

        bool d0Hit = false;
        for (int i = 0; i < 32; i++)
        {
            int sy = VRAM[(sat + i * 4) & 0x3FFF];
            if (sy == 0xD0) d0Hit = true;
            int pat = VRAM[(sat + i * 4 + 2) & 0x3FFF];
            int attr = VRAM[(sat + i * 4 + 3) & 0x3FFF];
            int colIdx = attr & 0x0F;
            int rgb = (colIdx == 0) ? 0x6E3B6E : Palette[colIdx];
            if (d0Hit) rgb = 0x555B66;
            if (size16) pat &= 0xFC;

            int cellX = (i & 7) * 16;
            int cellY = (i >> 3) * 16;

            // Vora vermella si l'sprite s'ha perdut per límit de 4 per línia
            if (!d0Hit && SpriteDropped[i])
            {
                for (int k = 0; k < 16; k++)
                {
                    SpriteAtlasBuffer[cellY * 128 + cellX + k] = 0xD93838;
                    SpriteAtlasBuffer[(cellY + 15) * 128 + cellX + k] = 0xD93838;
                    SpriteAtlasBuffer[(cellY + k) * 128 + cellX] = 0xD93838;
                    SpriteAtlasBuffer[(cellY + k) * 128 + cellX + 15] = 0xD93838;
                }
            }

            for (int ly = 0; ly < dim; ly++)
            {
                for (int lx = 0; lx < dim; lx++)
                {
                    int byteOff = (lx < 8) ? (pat * 8 + ly) : ((pat + 2) * 8 + ly);
                    int b = VRAM[(spt + byteOff) & 0x3FFF];
                    if ((b & (0x80 >> (lx & 7))) != 0)
                    {
                        SpriteAtlasBuffer[(cellY + pad + ly) * 128 + (cellX + pad + lx)] = rgb;
                    }
                }
            }
        }
    }

    // ==================== CÀRREGA DE BIOS I CARTUTXOS ====================
    public void LoadBios(byte[] data)
    {
        for (int b = 0; b < 4; b++) FillBytes(Slots8[0][b], 0xFF);
        for (int b = 0; b < 4; b++)
        {
            int off = b * 8192;
            if (off < data.Length)
                Array.Copy(data, off, Slots8[0][b], 0, Math.Min(8192, data.Length - off));
        }
        Reset();
    }

    public void LoadLogoRom(byte[] data)
    {
        FillBytes(Slots8[0][4], 0xFF);
        FillBytes(Slots8[0][5], 0xFF);
        if (data.Length > 0) Array.Copy(data, 0, Slots8[0][4], 0, Math.Min(8192, data.Length));
        if (data.Length > 8192) Array.Copy(data, 8192, Slots8[0][5], 0, Math.Min(8192, data.Length - 8192));
    }

    public void ClearCartridge()
    {
        for (int b = 0; b < 8; b++) FillBytes(Slots8[1][b], 0xFF);
        CartMapper = 0;
        CartBanks = null;
        CartBankCount = 0;
        SccActive = false;
    }

    public void LoadCartridge(byte[] data, int mapperType)
    {
        ClearCartridge();
        if (data == null || data.Length == 0) { Reset(); return; }

        if (mapperType == 0)
        {
            bool ab0 = data.Length >= 4 && data[0] == 0x41 && data[1] == 0x42;
            bool ab4000 = data.Length >= 0x4004 && data[0x4000] == 0x41 && data[0x4001] == 0x42;

            if (data.Length <= 16384)
            {
                int initAddr = ab0 ? (data[2] | (data[3] << 8)) : 0x4000;
                int startBlock = (ab0 && initAddr >= 0x8000 && initAddr < 0xC000) ? 4 : 2;
                Array.Copy(data, 0, Slots8[1][startBlock], 0, Math.Min(8192, data.Length));
                if (data.Length > 8192)
                    Array.Copy(data, 8192, Slots8[1][startBlock + 1], 0, Math.Min(8192, data.Length - 8192));
                else
                    Array.Copy(Slots8[1][startBlock], 0, Slots8[1][startBlock + 1], 0, 8192);
            }
            else if (data.Length <= 32768)
            {
                int startBlock = (!ab0 && ab4000) ? 0 : 2;
                for (int i = 0; i < 4; i++)
                {
                    int off = i * 8192;
                    if (off < data.Length && (startBlock + i) < 8)
                        Array.Copy(data, off, Slots8[1][startBlock + i], 0, Math.Min(8192, data.Length - off));
                }
            }
            else
            {
                int startBlock = (data.Length == 49152 && ab0) ? 2 : 0;
                for (int i = 0; i < 8; i++)
                {
                    int off = i * 8192;
                    if (off < data.Length && (startBlock + i) < 8)
                        Array.Copy(data, off, Slots8[1][startBlock + i], 0, Math.Min(8192, data.Length - off));
                }
            }
        }
        else
        {
            CartMapper = mapperType;
            CartBankCount = (data.Length + 8191) / 8192;
            if (CartBankCount < 2) CartBankCount = 2;
            CartBanks = new byte[CartBankCount][];
            for (int i = 0; i < CartBankCount; i++)
            {
                CartBanks[i] = new byte[8192];
                FillBytes(CartBanks[i], 0xFF);
                int off = i * 8192;
                if (off < data.Length)
                    Array.Copy(data, off, CartBanks[i], 0, Math.Min(8192, data.Length - off));
            }
        }
        Reset();
    }

    private void UpdateActiveMap()
    {
        for (int p = 0; p < 4; p++)
        {
            int s = (PortA8 >> (p * 2)) & 3;
            if (s == 1 && CartMapper != 0 && (p == 1 || p == 2))
            {
                int b = (p - 1) * 2;
                ActiveRead8[p * 2]     = CartBanks[MapperBanks[b]];
                ActiveRead8[p * 2 + 1] = CartBanks[MapperBanks[b + 1]];
            }
            else
            {
                ActiveRead8[p * 2]     = Slots8[s][p * 2];
                ActiveRead8[p * 2 + 1] = Slots8[s][p * 2 + 1];
            }
        }
    }

    private void SetPortA8(int val)
    {
        PortA8 = val & 0xFF;
        UpdateActiveMap();
    }

    // ==================== MAPPERS & KONAMI SCC ====================
    private int ReadScc(int addr)
    {
        int off = addr & 0xFF;
        if (off < 0x80) return SccWave[off];
        return 0xFF;
    }

    private void WriteScc(int addr, int val)
    {
        int off = addr & 0xFF;
        if (off < 0x80) SccWave[off] = (byte)val;
        else if (off < 0x8A)
        {
            int ch = (off - 0x80) >> 1;
            if ((off & 1) == 0) SccFreq[ch] = (SccFreq[ch] & 0x0F00) | val;
            else                SccFreq[ch] = (SccFreq[ch] & 0x00FF) | ((val & 0x0F) << 8);
        }
        else if (off < 0x8F) SccVol[off - 0x8A] = val & 0x0F;
        else if (off == 0x8F) SccEnable = val & 0x1F;
    }

    private void WriteCartMapper(int addr, int val)
    {
        if (CartBankCount <= 0) return;
        bool changed = false;

        switch (CartMapper)
        {
            case 1:
                if (addr >= 0x6000 && addr <= 0x7FFF) { MapperBanks[1] = val % CartBankCount; changed = true; }
                else if (addr >= 0x8000 && addr <= 0x9FFF) { MapperBanks[2] = val % CartBankCount; changed = true; }
                else if (addr >= 0xA000 && addr <= 0xBFFF) { MapperBanks[3] = val % CartBankCount; changed = true; }
                break;
            case 2:
                if (addr >= 0x5000 && addr <= 0x57FF) { MapperBanks[0] = val % CartBankCount; changed = true; }
                else if (addr >= 0x7000 && addr <= 0x77FF) { MapperBanks[1] = val % CartBankCount; changed = true; }
                else if (addr >= 0x9000 && addr <= 0x97FF)
                {
                    MapperBanks[2] = val % CartBankCount;
                    SccActive = ((val & 0x3F) == 0x3F);
                    changed = true;
                }
                else if (addr >= 0x9800 && addr <= 0x9FFF && SccActive) WriteScc(addr, val);
                else if (addr >= 0xB000 && addr <= 0xB7FF) { MapperBanks[3] = val % CartBankCount; changed = true; }
                break;
            case 3:
                if (addr >= 0x6000 && addr <= 0x67FF) { MapperBanks[0] = val % CartBankCount; changed = true; }
                else if (addr >= 0x6800 && addr <= 0x6FFF) { MapperBanks[1] = val % CartBankCount; changed = true; }
                else if (addr >= 0x7000 && addr <= 0x77FF) { MapperBanks[2] = val % CartBankCount; changed = true; }
                else if (addr >= 0x7800 && addr <= 0x7FFF) { MapperBanks[3] = val % CartBankCount; changed = true; }
                break;
            case 4:
                if (addr >= 0x6000 && addr <= 0x67FF)
                {
                    int b = (val * 2) % CartBankCount;
                    MapperBanks[0] = b; MapperBanks[1] = (b + 1) % CartBankCount; changed = true;
                }
                else if (addr >= 0x7000 && addr <= 0x77FF)
                {
                    int b = (val * 2) % CartBankCount;
                    MapperBanks[2] = b; MapperBanks[3] = (b + 1) % CartBankCount; changed = true;
                }
                break;
        }
        if (changed) UpdateActiveMap();
    }

    private int ReadMem(int addr)
    {
        addr &= 0xFFFF;
        if (SccActive && addr >= 0x9800 && addr <= 0x9FFF && ((PortA8 >> 4) & 3) == 1)
            return ReadScc(addr);
        return ActiveRead8[addr >> 13][addr & 0x1FFF];
    }

    private void WriteMem(int addr, int val)
    {
        addr &= 0xFFFF;
        int page = addr >> 14;
        int slot = (PortA8 >> (page * 2)) & 3;
        if (slot == 3) Slots8[3][addr >> 13][addr & 0x1FFF] = (byte)(val & 0xFF);
        else if (slot == 1 && CartMapper != 0) WriteCartMapper(addr, val & 0xFF);
    }

    private int Fetch8()
    {
        int b = ActiveRead8[PC >> 13][PC & 0x1FFF];
        PC = (PC + 1) & 0xFFFF;
        return b;
    }

    private int Fetch16()
    {
        int lo = Fetch8();
        int hi = Fetch8();
        return (hi << 8) | lo;
    }

    private void Push16(int w)
    {
        SP = (SP - 1) & 0xFFFF; WriteMem(SP, (w >> 8) & 0xFF);
        SP = (SP - 1) & 0xFFFF; WriteMem(SP, w & 0xFF);
    }

    private int Pop16()
    {
        int lo = ReadMem(SP); SP = (SP + 1) & 0xFFFF;
        int hi = ReadMem(SP); SP = (SP + 1) & 0xFFFF;
        return (hi << 8) | lo;
    }

    // ==================== SINTETITZADOR PSG AY-3-8910 + KONAMI SCC ====================
    private void WritePsgReg(int reg, int val)
    {
        if (reg == 14) return;
        PsgRegs[reg] = (byte)val;
        if (reg == 13)
        {
            int shape = val & 0x0F;
            EnvContinue = (shape & 0x08) != 0;
            EnvAttack   = (shape & 0x04) != 0;
            EnvAlt      = (shape & 0x02) != 0;
            EnvHold     = (shape & 0x01) != 0;
            EnvHolding  = false;
            EnvCount    = 0;
            EnvStep     = 0;
            EnvLevel    = EnvAttack ? 0 : 15;
        }
    }

    private void StepEnvelope()
    {
        EnvStep++;
        if (EnvStep >= 16)
        {
            EnvStep = 0;
            if (!EnvContinue) { EnvLevel = 0; EnvHolding = true; return; }
            if (EnvAlt) EnvAttack = !EnvAttack;
            if (EnvHold) { EnvLevel = EnvAttack ? 15 : 0; EnvHolding = true; return; }
            EnvLevel = EnvAttack ? 0 : 15;
        }
        else EnvLevel = EnvAttack ? EnvStep : (15 - EnvStep);
    }

    private void StepPsgTick()
    {
        for (int i = 0; i < 3; i++)
        {
            int period = PsgRegs[i * 2] | ((PsgRegs[i * 2 + 1] & 0x0F) << 8);
            if (period == 0) period = 1;
            ToneCount[i]++;
            if (ToneCount[i] >= period) { ToneCount[i] = 0; ToneOut[i] = !ToneOut[i]; }
        }

        PsgHalfTick = !PsgHalfTick;
        if (PsgHalfTick)
        {
            int nPeriod = PsgRegs[6] & 0x1F;
            if (nPeriod == 0) nPeriod = 1;
            NoiseCount++;
            if (NoiseCount >= nPeriod)
            {
                NoiseCount = 0;
                int bit = (NoiseLfsr & 1) ^ ((NoiseLfsr >> 3) & 1);
                NoiseLfsr = (NoiseLfsr >> 1) | (bit << 16);
                NoiseOut = (NoiseLfsr & 1) != 0;
            }
            if (!EnvHolding)
            {
                int ePeriod = PsgRegs[11] | (PsgRegs[12] << 8);
                if (ePeriod == 0) ePeriod = 1;
                EnvCount++;
                if (EnvCount >= ePeriod) { EnvCount = 0; StepEnvelope(); }
            }
        }
    }

    private short MixAudioSample()
    {
        int mixer = PsgRegs[7];
        int mix = 0;

        for (int i = 0; i < 3; i++)
        {
            bool toneDis  = ((mixer >> i) & 1) != 0;
            bool noiseDis = ((mixer >> (i + 3)) & 1) != 0;
            if ((toneDis || ToneOut[i]) && (noiseDis || NoiseOut))
            {
                int volReg = PsgRegs[8 + i];
                int level = ((volReg & 0x10) != 0) ? EnvLevel : (volReg & 0x0F);
                mix += PsgVolTable[level];
            }
        }

        if ((PortAA & 0x80) != 0) mix += 3200;

        if (CartMapper == 2 && SccEnable != 0)
        {
            int sccMix = 0;
            for (int i = 0; i < 5; i++)
            {
                if ((SccEnable & (1 << i)) != 0 && SccFreq[i] >= 9)
                {
                    int wOff = ((i == 4) ? 96 : (i * 32)) + SccPos[i];
                    sccMix += ((sbyte)SccWave[wOff]) * SccVol[i];
                }
            }
            mix += (sccMix * 3) >> 1;
        }

        double hp = mix - HpPrevIn + 0.995 * HpPrevOut;
        HpPrevIn = mix;
        HpPrevOut = hp;

        if (AudioMuted) return 0;

        int scaled = (int)(hp * AudioVolume);
        if (scaled > 32767) scaled = 32767;
        else if (scaled < -32768) scaled = -32768;
        return (short)scaled;
    }

    private void StepAudio(int cpuCycles)
    {
        PsgCycleAccum += cpuCycles;
        while (PsgCycleAccum >= 16)
        {
            PsgCycleAccum -= 16;
            StepPsgTick();
        }

        if (CartMapper == 2 && SccEnable != 0)
        {
            for (int i = 0; i < 5; i++)
            {
                int period = SccFreq[i] + 1;
                if (period >= 10)
                {
                    SccCount[i] += cpuCycles;
                    while (SccCount[i] >= period)
                    {
                        SccCount[i] -= period;
                        SccPos[i] = (SccPos[i] + 1) & 31;
                    }
                }
            }
        }

        SampleCycleAccum += cpuCycles;
        while (SampleCycleAccum >= CyclesPerSample)
        {
            SampleCycleAccum -= CyclesPerSample;
            if (AudioSamples < AudioBuffer.Length)
                AudioBuffer[AudioSamples++] = MixAudioSample();
        }
    }

    // ==================== PORTS I/O ====================
    private void OutPort(int port, int val)
    {
        port &= 0xFF; val &= 0xFF;
        switch (port)
        {
            case 0x98:
                VRAM[VdpAddr & 0x3FFF] = (byte)val;
                VdpAddr = (VdpAddr + 1) & 0x3FFF;
                VdpLatch = false;
                break;
            case 0x99:
                if (!VdpLatch) { VdpFirstByte = val; VdpLatch = true; }
                else
                {
                    VdpLatch = false;
                    int cmd = val & 0xC0;
                    if (cmd == 0x80) VdpRegs[val & 0x07] = (byte)VdpFirstByte;
                    else
                    {
                        VdpAddr = ((val & 0x3F) << 8) | VdpFirstByte;
                        if (cmd == 0x00)
                        {
                            VdpReadBuffer = VRAM[VdpAddr & 0x3FFF];
                            VdpAddr = (VdpAddr + 1) & 0x3FFF;
                        }
                    }
                }
                break;
            case 0xA0: PsgLatch = val & 0x0F; break;
            case 0xA1: WritePsgReg(PsgLatch, val); break;
            case 0xA8: SetPortA8(val); break;
            case 0xAA: PortAA = val; break;
            case 0xAB:
                if ((val & 0x80) == 0)
                {
                    int bit = (val >> 1) & 0x07;
                    if ((val & 1) != 0) PortAA |= (1 << bit);
                    else PortAA &= ~(1 << bit);
                }
                break;
        }
    }

    private int InPort(int port)
    {
        port &= 0xFF;
        switch (port)
        {
            case 0x98:
                int r = VdpReadBuffer;
                VdpReadBuffer = VRAM[VdpAddr & 0x3FFF];
                VdpAddr = (VdpAddr + 1) & 0x3FFF;
                VdpLatch = false;
                return r;
            case 0x99:
                int st = VdpStatus;
                VdpStatus &= 0x1F;
                VdpLatch = false;
                return st;
            case 0xA2:
                if (PsgLatch == 14)
                {
                    int joyPort = ((PsgRegs[15] & 0x40) != 0) ? 1 : 0;
                    return JoyState[joyPort];
                }
                return PsgRegs[PsgLatch];
            case 0xA8: return PortA8;
            case 0xA9:
                int row = PortAA & 0x0F;
                return (row < 11) ? KeyMatrix[row] : 0xFF;
            case 0xAA: return PortAA;
            default: return 0xFF;
        }
    }

    // ==================== VDP TMS9918A (SCANLINES + SPRITES + TRACKING) ====================
    private void RenderScanline(int y)
    {
        if (y == 0)
        {
            for (int i = 0; i < 32; i++) SpriteDropped[i] = false;
        }

        int bgColor = Palette[VdpRegs[7] & 0x0F];
        int fgColor = Palette[(VdpRegs[7] >> 4) & 0x0F];
        int rowOff = y * 256;

        if ((VdpRegs[1] & 0x40) == 0)
        {
            for (int x = 0; x < 256; x++) FrameBuffer[rowOff + x] = bgColor;
            return;
        }

        int nameTable = (VdpRegs[2] & 0x0F) << 10;
        int tileRow = y >> 3;
        int fineY = y & 7;
        bool m1 = (VdpRegs[1] & 0x10) != 0;
        bool m2 = (VdpRegs[1] & 0x08) != 0;
        bool m3 = (VdpRegs[0] & 0x02) != 0;

        if (m1)
        {
            int pattTable = (VdpRegs[4] & 0x07) << 11;
            for (int x = 0; x < 8; x++) FrameBuffer[rowOff + x] = bgColor;
            for (int col = 0; col < 40; col++)
            {
                int ch = VRAM[(nameTable + tileRow * 40 + col) & 0x3FFF];
                int bits = VRAM[(pattTable + ch * 8 + fineY) & 0x3FFF];
                int pxBase = rowOff + 8 + col * 6;
                for (int px = 0; px < 6; px++)
                    FrameBuffer[pxBase + px] = ((bits & (0x80 >> px)) != 0) ? fgColor : bgColor;
            }
            for (int x = 248; x < 256; x++) FrameBuffer[rowOff + x] = bgColor;
            return;
        }
        else if (m2)
        {
            int pattTable = (VdpRegs[4] & 0x07) << 11;
            int subRow = (y >> 2) & 7;
            for (int col = 0; col < 32; col++)
            {
                int ch = VRAM[(nameTable + tileRow * 32 + col) & 0x3FFF];
                int colByte = VRAM[(pattTable + ch * 8 + subRow) & 0x3FFF];
                int cL = (colByte >> 4) & 0x0F;
                int cR = colByte & 0x0F;
                int rgbL = (cL == 0) ? bgColor : Palette[cL];
                int rgbR = (cR == 0) ? bgColor : Palette[cR];
                int pxBase = rowOff + col * 8;
                for (int i = 0; i < 4; i++) FrameBuffer[pxBase + i] = rgbL;
                for (int i = 4; i < 8; i++) FrameBuffer[pxBase + i] = rgbR;
            }
        }
        else if (m3)
        {
            int bank = (y >> 6) & 3;
            int pattBase = (VdpRegs[4] & 0x04) << 11;
            int colorBase = (VdpRegs[3] & 0x80) << 6;
            int pattMask = ((VdpRegs[4] & 0x03) << 8) | 0xFF;
            int colorMask = ((VdpRegs[3] & 0x7F) << 3) | 0x07;

            for (int col = 0; col < 32; col++)
            {
                int ch = VRAM[(nameTable + tileRow * 32 + col) & 0x3FFF];
                int fullIdx = (bank << 8) | ch;
                int bits = VRAM[(pattBase + (fullIdx & pattMask) * 8 + fineY) & 0x3FFF];
                int colByte = VRAM[(colorBase + (fullIdx & colorMask) * 8 + fineY) & 0x3FFF];
                int fgIdx = (colByte >> 4) & 0x0F;
                int bgIdx = colByte & 0x0F;
                int c1 = (fgIdx == 0) ? bgColor : Palette[fgIdx];
                int c0 = (bgIdx == 0) ? bgColor : Palette[bgIdx];
                int pxBase = rowOff + col * 8;
                for (int px = 0; px < 8; px++)
                    FrameBuffer[pxBase + px] = ((bits & (0x80 >> px)) != 0) ? c1 : c0;
            }
        }
        else
        {
            int colorTable = VdpRegs[3] << 6;
            int pattTable = (VdpRegs[4] & 0x07) << 11;
            for (int col = 0; col < 32; col++)
            {
                int ch = VRAM[(nameTable + tileRow * 32 + col) & 0x3FFF];
                int bits = VRAM[(pattTable + ch * 8 + fineY) & 0x3FFF];
                int colByte = VRAM[(colorTable + (ch >> 3)) & 0x3FFF];
                int fgIdx = (colByte >> 4) & 0x0F;
                int bgIdx = colByte & 0x0F;
                int c1 = (fgIdx == 0) ? bgColor : Palette[fgIdx];
                int c0 = (bgIdx == 0) ? bgColor : Palette[bgIdx];
                int pxBase = rowOff + col * 8;
                for (int px = 0; px < 8; px++)
                    FrameBuffer[pxBase + px] = ((bits & (0x80 >> px)) != 0) ? c1 : c0;
            }
        }

        int sat = (VdpRegs[5] & 0x7F) << 7;
        int spt = (VdpRegs[6] & 0x07) << 11;
        bool size16 = (VdpRegs[1] & 0x02) != 0;
        bool mag = (VdpRegs[1] & 0x01) != 0;
        int baseDim = size16 ? 16 : 8;
        int drawDim = mag ? baseDim * 2 : baseDim;

        for (int x = 0; x < 256; x++) SpriteMask[x] = false;
        int visibleCount = 0;

        for (int i = 0; i < 32; i++)
        {
            int sy = VRAM[(sat + i * 4) & 0x3FFF];
            if (sy == 0xD0) break;
            int topY = (sy > 208 ? sy - 256 : sy) + 1;
            int dy = y - topY;
            if (dy < 0 || dy >= drawDim) continue;

            visibleCount++;
            if (visibleCount > 4)
            {
                if ((VdpStatus & 0x40) == 0) VdpStatus = (VdpStatus & 0xE0) | 0x40 | i;
                SpriteDropped[i] = true;
                for (int j = i + 1; j < 32; j++)
                {
                    int sy2 = VRAM[(sat + j * 4) & 0x3FFF];
                    if (sy2 == 0xD0) break;
                    int topY2 = (sy2 > 208 ? sy2 - 256 : sy2) + 1;
                    int dy2 = y - topY2;
                    if (dy2 >= 0 && dy2 < drawDim) SpriteDropped[j] = true;
                }
                break;
            }

            int sx = VRAM[(sat + i * 4 + 1) & 0x3FFF];
            int pat = VRAM[(sat + i * 4 + 2) & 0x3FFF];
            int attr = VRAM[(sat + i * 4 + 3) & 0x3FFF];
            if ((attr & 0x80) != 0) sx -= 32;
            int colIdx = attr & 0x0F;
            if (colIdx == 0) continue;
            int rgb = Palette[colIdx];

            int line = mag ? (dy >> 1) : dy;
            if (size16) pat &= 0xFC;

            for (int px = 0; px < drawDim; px++)
            {
                int screenX = sx + px;
                if (screenX < 0 || screenX >= 256) continue;
                int bitX = mag ? (px >> 1) : px;
                int byteOff = (bitX < 8) ? (pat * 8 + line) : ((pat + 2) * 8 + line);
                int b = VRAM[(spt + byteOff) & 0x3FFF];
                if ((b & (0x80 >> (bitX & 7))) != 0)
                {
                    if (SpriteMask[screenX]) VdpStatus |= 0x20;
                    else
                    {
                        SpriteMask[screenX] = true;
                        FrameBuffer[rowOff + screenX] = rgb;
                    }
                }
            }
        }
    }

    // ==================== ALU & REGISTRES Z80 ====================
    private int GetReg8(int idx)
    {
        switch (idx)
        {
            case 0: return B; case 1: return C; case 2: return D; case 3: return E;
            case 4: return H; case 5: return L; case 6: return ReadMem((H << 8) | L);
            default: return A;
        }
    }

    private void SetReg8(int idx, int val)
    {
        val &= 0xFF;
        switch (idx)
        {
            case 0: B = val; break; case 1: C = val; break; case 2: D = val; break; case 3: E = val; break;
            case 4: H = val; break; case 5: L = val; break; case 6: WriteMem((H << 8) | L, val); break;
            default: A = val; break;
        }
    }

    private void Add8(int val, int carry)
    {
        int sum = A + val + carry;
        int res = sum & 0xFF;
        int h = ((A & 0x0F) + (val & 0x0F) + carry) > 0x0F ? 0x10 : 0;
        int v = (((A ^ val) & 0x80) == 0 && ((A ^ res) & 0x80) != 0) ? 0x04 : 0;
        int c = sum > 0xFF ? 0x01 : 0;
        A = res;
        F = (res & 0x80) | (res == 0 ? 0x40 : 0) | h | v | c;
    }

    private void Sub8(int val, int carry, bool save)
    {
        int diff = A - val - carry;
        int res = diff & 0xFF;
        int h = ((A & 0x0F) - (val & 0x0F) - carry) < 0 ? 0x10 : 0;
        int v = (((A ^ val) & 0x80) != 0 && ((A ^ res) & 0x80) != 0) ? 0x04 : 0;
        int c = diff < 0 ? 0x01 : 0;
        if (save) A = res;
        F = (res & 0x80) | (res == 0 ? 0x40 : 0) | h | v | 0x02 | c;
    }

    private void ExecAlu(int op, int val)
    {
        switch (op)
        {
            case 0: Add8(val, 0); break;
            case 1: Add8(val, F & 1); break;
            case 2: Sub8(val, 0, true); break;
            case 3: Sub8(val, F & 1, true); break;
            case 4: A &= val; F = SZP[A] | 0x10; break;
            case 5: A ^= val; F = SZP[A]; break;
            case 6: A |= val; F = SZP[A]; break;
            case 7: Sub8(val, 0, false); break;
        }
    }

    private int Inc8(int val)
    {
        int res = (val + 1) & 0xFF;
        int h = ((val & 0x0F) == 0x0F) ? 0x10 : 0;
        int v = (val == 0x7F) ? 0x04 : 0;
        F = (F & 0x01) | (res & 0x80) | (res == 0 ? 0x40 : 0) | h | v;
        return res;
    }

    private int Dec8(int val)
    {
        int res = (val - 1) & 0xFF;
        int h = ((val & 0x0F) == 0x00) ? 0x10 : 0;
        int v = (val == 0x80) ? 0x04 : 0;
        F = (F & 0x01) | (res & 0x80) | (res == 0 ? 0x40 : 0) | h | v | 0x02;
        return res;
    }

    private int Add16(int a, int b)
    {
        int sum = a + b;
        int h = ((a & 0x0FFF) + (b & 0x0FFF)) > 0x0FFF ? 0x10 : 0;
        F = (F & 0xC4) | h | (sum > 0xFFFF ? 0x01 : 0);
        return sum & 0xFFFF;
    }

    private bool CheckCond(int cc)
    {
        switch (cc)
        {
            case 0: return (F & 0x40) == 0;
            case 1: return (F & 0x40) != 0;
            case 2: return (F & 0x01) == 0;
            case 3: return (F & 0x01) != 0;
            case 4: return (F & 0x04) == 0;
            case 5: return (F & 0x04) != 0;
            case 6: return (F & 0x80) == 0;
            default: return (F & 0x80) != 0;
        }
    }

    private int ExecBitOp(int op, int val)
    {
        int x = (op >> 6) & 3;
        int y = (op >> 3) & 7;
        if (x == 0)
        {
            int cIn = F & 1, c = 0, res = 0;
            switch (y)
            {
                case 0: c = (val >> 7) & 1; res = ((val << 1) | c) & 0xFF; break;
                case 1: c = val & 1; res = ((val >> 1) | (c << 7)) & 0xFF; break;
                case 2: c = (val >> 7) & 1; res = ((val << 1) | cIn) & 0xFF; break;
                case 3: c = val & 1; res = ((val >> 1) | (cIn << 7)) & 0xFF; break;
                case 4: c = (val >> 7) & 1; res = (val << 1) & 0xFF; break;
                case 5: c = val & 1; res = ((val >> 1) | (val & 0x80)) & 0xFF; break;
                case 6: c = (val >> 7) & 1; res = ((val << 1) | 1) & 0xFF; break;
                case 7: c = val & 1; res = (val >> 1) & 0xFF; break;
            }
            F = SZP[res] | c;
            return res;
        }
        if (x == 1)
        {
            bool set = (val & (1 << y)) != 0;
            F = (F & 0x01) | 0x10 | (set ? ((y == 7) ? 0x80 : 0) : 0x44);
            return val;
        }
        if (x == 2) return val & ~(1 << y) & 0xFF;
        return val | (1 << y);
    }

    private void ExecCB()
    {
        int op = Fetch8();
        int r = op & 7;
        int res = ExecBitOp(op, GetReg8(r));
        if (((op >> 6) & 3) != 1) SetReg8(r, res);
        Cycles += (r == 6) ? 15 : 8;
    }

    private void ExecIndex(bool isIY)
    {
        int idx = isIY ? IY : IX;
        int op = Fetch8();
        if (op == 0xDD) { ExecIndex(false); return; }
        if (op == 0xFD) { ExecIndex(true); return; }

        if (op == 0xCB)
        {
            int d = (sbyte)Fetch8();
            int cb = Fetch8();
            int addr = (idx + d) & 0xFFFF;
            int res = ExecBitOp(cb, ReadMem(addr));
            if (((cb >> 6) & 3) != 1)
            {
                WriteMem(addr, res);
                int r = cb & 7;
                if (r != 6) SetReg8(r, res);
            }
            Cycles += 23;
            return;
        }

        switch (op)
        {
            case 0x09: idx = Add16(idx, (B << 8) | C); Cycles += 15; break;
            case 0x19: idx = Add16(idx, (D << 8) | E); Cycles += 15; break;
            case 0x29: idx = Add16(idx, idx); Cycles += 15; break;
            case 0x39: idx = Add16(idx, SP); Cycles += 15; break;
            case 0x21: idx = Fetch16(); Cycles += 14; break;
            case 0x22: { int a = Fetch16(); WriteMem(a, idx & 0xFF); WriteMem(a + 1, idx >> 8); Cycles += 20; break; }
            case 0x2A: { int a = Fetch16(); idx = ReadMem(a) | (ReadMem(a + 1) << 8); Cycles += 20; break; }
            case 0x23: idx = (idx + 1) & 0xFFFF; Cycles += 10; break;
            case 0x2B: idx = (idx - 1) & 0xFFFF; Cycles += 10; break;
            case 0x24: idx = (Inc8(idx >> 8) << 8) | (idx & 0xFF); Cycles += 8; break;
            case 0x25: idx = (Dec8(idx >> 8) << 8) | (idx & 0xFF); Cycles += 8; break;
            case 0x26: idx = (Fetch8() << 8) | (idx & 0xFF); Cycles += 11; break;
            case 0x2C: idx = (idx & 0xFF00) | Inc8(idx & 0xFF); Cycles += 8; break;
            case 0x2D: idx = (idx & 0xFF00) | Dec8(idx & 0xFF); Cycles += 8; break;
            case 0x2E: idx = (idx & 0xFF00) | Fetch8(); Cycles += 11; break;
            case 0x34: { int a = (idx + (sbyte)Fetch8()) & 0xFFFF; WriteMem(a, Inc8(ReadMem(a))); Cycles += 23; break; }
            case 0x35: { int a = (idx + (sbyte)Fetch8()) & 0xFFFF; WriteMem(a, Dec8(ReadMem(a))); Cycles += 23; break; }
            case 0x36: { int a = (idx + (sbyte)Fetch8()) & 0xFFFF; WriteMem(a, Fetch8()); Cycles += 19; break; }
            case 0xE1: idx = Pop16(); Cycles += 14; break;
            case 0xE5: Push16(idx); Cycles += 15; break;
            case 0xE3: { int t = Pop16(); Push16(idx); idx = t; Cycles += 23; break; }
            case 0xE9: PC = idx; Cycles += 8; break;
            case 0xF9: SP = idx; Cycles += 10; break;
            default:
                if ((op & 0xC0) == 0x40 && op != 0x76)
                {
                    int dst = (op >> 3) & 7, src = op & 7;
                    if (dst == 6) { WriteMem((idx + (sbyte)Fetch8()) & 0xFFFF, GetReg8(src)); Cycles += 19; }
                    else if (src == 6) { SetReg8(dst, ReadMem((idx + (sbyte)Fetch8()) & 0xFFFF)); Cycles += 19; }
                    else
                    {
                        int v = (src == 4) ? (idx >> 8) : (src == 5 ? (idx & 0xFF) : GetReg8(src));
                        if (dst == 4) idx = ((v & 0xFF) << 8) | (idx & 0xFF);
                        else if (dst == 5) idx = (idx & 0xFF00) | (v & 0xFF);
                        else SetReg8(dst, v);
                        Cycles += 8;
                    }
                }
                else if ((op & 0xC0) == 0x80)
                {
                    int alu = (op >> 3) & 7, src = op & 7;
                    if (src == 6) { ExecAlu(alu, ReadMem((idx + (sbyte)Fetch8()) & 0xFFFF)); Cycles += 19; }
                    else
                    {
                        int v = (src == 4) ? (idx >> 8) : (src == 5 ? (idx & 0xFF) : GetReg8(src));
                        ExecAlu(alu, v); Cycles += 8;
                    }
                }
                else { ExecOp(op); return; }
                break;
        }
        if (isIY) IY = idx; else IX = idx;
    }

    private void ExecED()
    {
        int op = Fetch8();
        if ((op & 0xC7) == 0x40)
        {
            int r = (op >> 3) & 7;
            int v = InPort(C);
            if (r != 6) SetReg8(r, v);
            F = (F & 1) | SZP[v];
            Cycles += 12; return;
        }
        if ((op & 0xC7) == 0x41)
        {
            int r = (op >> 3) & 7;
            OutPort(C, r == 6 ? 0 : GetReg8(r));
            Cycles += 12; return;
        }
        if ((op & 0xC7) == 0x42)
        {
            int hl = (H << 8) | L;
            int ss = 0;
            switch ((op >> 4) & 3)
            {
                case 0: ss = (B << 8) | C; break;
                case 1: ss = (D << 8) | E; break;
                case 2: ss = hl; break;
                case 3: ss = SP; break;
            }
            int cy = F & 1;
            if ((op & 0x08) == 0)
            {
                int diff = hl - ss - cy, res = diff & 0xFFFF;
                int h = ((hl & 0x0FFF) - (ss & 0x0FFF) - cy) < 0 ? 0x10 : 0;
                int v = (((hl ^ ss) & 0x8000) != 0 && ((hl ^ res) & 0x8000) != 0) ? 0x04 : 0;
                H = res >> 8; L = res & 0xFF;
                F = ((res & 0x8000) != 0 ? 0x80 : 0) | (res == 0 ? 0x40 : 0) | h | v | 0x02 | (diff < 0 ? 1 : 0);
            }
            else
            {
                int sum = hl + ss + cy, res = sum & 0xFFFF;
                int h = ((hl & 0x0FFF) + (ss & 0x0FFF) + cy) > 0x0FFF ? 0x10 : 0;
                int v = (((hl ^ ss) & 0x8000) == 0 && ((hl ^ res) & 0x8000) != 0) ? 0x04 : 0;
                H = res >> 8; L = res & 0xFF;
                F = ((res & 0x8000) != 0 ? 0x80 : 0) | (res == 0 ? 0x40 : 0) | h | v | (sum > 0xFFFF ? 1 : 0);
            }
            Cycles += 15; return;
        }

        switch (op)
        {
            case 0x43: { int a = Fetch16(); WriteMem(a, C); WriteMem(a + 1, B); Cycles += 20; break; }
            case 0x53: { int a = Fetch16(); WriteMem(a, E); WriteMem(a + 1, D); Cycles += 20; break; }
            case 0x63: { int a = Fetch16(); WriteMem(a, L); WriteMem(a + 1, H); Cycles += 20; break; }
            case 0x73: { int a = Fetch16(); WriteMem(a, SP & 0xFF); WriteMem(a + 1, SP >> 8); Cycles += 20; break; }
            case 0x4B: { int a = Fetch16(); C = ReadMem(a); B = ReadMem(a + 1); Cycles += 20; break; }
            case 0x5B: { int a = Fetch16(); E = ReadMem(a); D = ReadMem(a + 1); Cycles += 20; break; }
            case 0x6B: { int a = Fetch16(); L = ReadMem(a); H = ReadMem(a + 1); Cycles += 20; break; }
            case 0x7B: { int a = Fetch16(); SP = ReadMem(a) | (ReadMem(a + 1) << 8); Cycles += 20; break; }
            case 0x44: case 0x4C: case 0x54: case 0x5C: case 0x64: case 0x6C: case 0x74: case 0x7C:
                { int t = A; A = 0; Sub8(t, 0, true); Cycles += 8; break; }
            case 0x45: case 0x55: case 0x65: case 0x75: IFF1 = IFF2; PC = Pop16(); Cycles += 14; break;
            case 0x4D: case 0x5D: case 0x6D: case 0x7D: PC = Pop16(); Cycles += 14; break;
            case 0x47: I = A; Cycles += 9; break;
            case 0x4F: R = A; Cycles += 9; break;
            case 0x57: A = I; F = (F & 1) | (A & 0x80) | (A == 0 ? 0x40 : 0) | (IFF2 ? 0x04 : 0); Cycles += 9; break;
            case 0x5F: A = R; F = (F & 1) | (A & 0x80) | (A == 0 ? 0x40 : 0) | (IFF2 ? 0x04 : 0); Cycles += 9; break;
            case 0x67:
                { int hl = (H << 8) | L, m = ReadMem(hl); WriteMem(hl, ((A & 0x0F) << 4) | (m >> 4)); A = (A & 0xF0) | (m & 0x0F); F = (F & 1) | SZP[A]; Cycles += 18; break; }
            case 0x6F:
                { int hl = (H << 8) | L, m = ReadMem(hl); WriteMem(hl, ((m << 4) | (A & 0x0F)) & 0xFF); A = (A & 0xF0) | (m >> 4); F = (F & 1) | SZP[A]; Cycles += 18; break; }
            case 0xA0: case 0xB0: case 0xA8: case 0xB8:
                {
                    int step = ((op & 8) == 0) ? 1 : -1;
                    int hl = (H << 8) | L, de = (D << 8) | E, bc = (B << 8) | C;
                    WriteMem(de, ReadMem(hl));
                    hl = (hl + step) & 0xFFFF; de = (de + step) & 0xFFFF; bc = (bc - 1) & 0xFFFF;
                    H = hl >> 8; L = hl & 0xFF; D = de >> 8; E = de & 0xFF; B = bc >> 8; C = bc & 0xFF;
                    F = (F & 0xC1) | (bc != 0 ? 0x04 : 0);
                    if ((op & 0x10) != 0 && bc != 0) { PC = (PC - 2) & 0xFFFF; Cycles += 21; } else Cycles += 16;
                    break;
                }
            case 0xA1: case 0xB1: case 0xA9: case 0xB9:
                {
                    int step = ((op & 8) == 0) ? 1 : -1;
                    int hl = (H << 8) | L, bc = (B << 8) | C;
                    int v = ReadMem(hl), res = (A - v) & 0xFF;
                    int h = ((A & 0x0F) - (v & 0x0F)) < 0 ? 0x10 : 0;
                    hl = (hl + step) & 0xFFFF; bc = (bc - 1) & 0xFFFF;
                    H = hl >> 8; L = hl & 0xFF; B = bc >> 8; C = bc & 0xFF;
                    F = (F & 1) | (res & 0x80) | (res == 0 ? 0x40 : 0) | h | (bc != 0 ? 0x04 : 0) | 0x02;
                    if ((op & 0x10) != 0 && bc != 0 && res != 0) { PC = (PC - 2) & 0xFFFF; Cycles += 21; } else Cycles += 16;
                    break;
                }
            case 0xA2: case 0xB2: case 0xAA: case 0xBA:
                {
                    int step = ((op & 8) == 0) ? 1 : -1;
                    int hl = (H << 8) | L;
                    WriteMem(hl, InPort(C));
                    hl = (hl + step) & 0xFFFF; B = (B - 1) & 0xFF;
                    H = hl >> 8; L = hl & 0xFF;
                    F = (F & 1) | (B & 0x80) | (B == 0 ? 0x40 : 0) | 0x02;
                    if ((op & 0x10) != 0 && B != 0) { PC = (PC - 2) & 0xFFFF; Cycles += 21; } else Cycles += 16;
                    break;
                }
            case 0xA3: case 0xB3: case 0xAB: case 0xBB:
                {
                    int step = ((op & 8) == 0) ? 1 : -1;
                    int hl = (H << 8) | L;
                    OutPort(C, ReadMem(hl));
                    hl = (hl + step) & 0xFFFF; B = (B - 1) & 0xFF;
                    H = hl >> 8; L = hl & 0xFF;
                    F = (F & 1) | (B & 0x80) | (B == 0 ? 0x40 : 0) | 0x02;
                    if ((op & 0x10) != 0 && B != 0) { PC = (PC - 2) & 0xFFFF; Cycles += 21; } else Cycles += 16;
                    break;
                }
            default: Cycles += 8; break;
        }
    }

    private void ExecOp(int op)
    {
        if (op >= 0x40 && op <= 0x7F)
        {
            if (op == 0x76) { Halted = true; PC = (PC - 1) & 0xFFFF; Cycles += 4; return; }
            int dst = (op >> 3) & 7, src = op & 7;
            SetReg8(dst, GetReg8(src));
            Cycles += (dst == 6 || src == 6) ? 7 : 4;
            return;
        }
        if (op >= 0x80 && op <= 0xBF)
        {
            int src = op & 7;
            ExecAlu((op >> 3) & 7, GetReg8(src));
            Cycles += (src == 6) ? 7 : 4;
            return;
        }

        switch (op)
        {
            case 0x00: Cycles += 4; break;
            case 0x01: { int w = Fetch16(); B = w >> 8; C = w & 0xFF; Cycles += 10; break; }
            case 0x11: { int w = Fetch16(); D = w >> 8; E = w & 0xFF; Cycles += 10; break; }
            case 0x21: { int w = Fetch16(); H = w >> 8; L = w & 0xFF; Cycles += 10; break; }
            case 0x31: SP = Fetch16(); Cycles += 10; break;
            case 0x02: WriteMem((B << 8) | C, A); Cycles += 7; break;
            case 0x12: WriteMem((D << 8) | E, A); Cycles += 7; break;
            case 0x0A: A = ReadMem((B << 8) | C); Cycles += 7; break;
            case 0x1A: A = ReadMem((D << 8) | E); Cycles += 7; break;
            case 0x22: { int a = Fetch16(); WriteMem(a, L); WriteMem(a + 1, H); Cycles += 16; break; }
            case 0x2A: { int a = Fetch16(); L = ReadMem(a); H = ReadMem(a + 1); Cycles += 16; break; }
            case 0x32: WriteMem(Fetch16(), A); Cycles += 13; break;
            case 0x3A: A = ReadMem(Fetch16()); Cycles += 13; break;
            case 0x03: { int w = (((B << 8) | C) + 1) & 0xFFFF; B = w >> 8; C = w & 0xFF; Cycles += 6; break; }
            case 0x13: { int w = (((D << 8) | E) + 1) & 0xFFFF; D = w >> 8; E = w & 0xFF; Cycles += 6; break; }
            case 0x23: { int w = (((H << 8) | L) + 1) & 0xFFFF; H = w >> 8; L = w & 0xFF; Cycles += 6; break; }
            case 0x33: SP = (SP + 1) & 0xFFFF; Cycles += 6; break;
            case 0x0B: { int w = (((B << 8) | C) - 1) & 0xFFFF; B = w >> 8; C = w & 0xFF; Cycles += 6; break; }
            case 0x1B: { int w = (((D << 8) | E) - 1) & 0xFFFF; D = w >> 8; E = w & 0xFF; Cycles += 6; break; }
            case 0x2B: { int w = (((H << 8) | L) - 1) & 0xFFFF; H = w >> 8; L = w & 0xFF; Cycles += 6; break; }
            case 0x3B: SP = (SP - 1) & 0xFFFF; Cycles += 6; break;
            case 0x09: { int r = Add16((H << 8) | L, (B << 8) | C); H = r >> 8; L = r & 0xFF; Cycles += 11; break; }
            case 0x19: { int r = Add16((H << 8) | L, (D << 8) | E); H = r >> 8; L = r & 0xFF; Cycles += 11; break; }
            case 0x29: { int hl = (H << 8) | L; int r = Add16(hl, hl); H = r >> 8; L = r & 0xFF; Cycles += 11; break; }
            case 0x39: { int r = Add16((H << 8) | L, SP); H = r >> 8; L = r & 0xFF; Cycles += 11; break; }
            case 0x04: case 0x0C: case 0x14: case 0x1C: case 0x24: case 0x2C: case 0x34: case 0x3C:
                { int r = (op >> 3) & 7; SetReg8(r, Inc8(GetReg8(r))); Cycles += (r == 6) ? 11 : 4; break; }
            case 0x05: case 0x0D: case 0x15: case 0x1D: case 0x25: case 0x2D: case 0x35: case 0x3D:
                { int r = (op >> 3) & 7; SetReg8(r, Dec8(GetReg8(r))); Cycles += (r == 6) ? 11 : 4; break; }
            case 0x06: case 0x0E: case 0x16: case 0x1E: case 0x26: case 0x2E: case 0x36: case 0x3E:
                { int r = (op >> 3) & 7; SetReg8(r, Fetch8()); Cycles += (r == 6) ? 10 : 7; break; }
            case 0x07: { int c = (A >> 7) & 1; A = ((A << 1) | c) & 0xFF; F = (F & 0xC4) | c; Cycles += 4; break; }
            case 0x0F: { int c = A & 1; A = ((A >> 1) | (c << 7)) & 0xFF; F = (F & 0xC4) | c; Cycles += 4; break; }
            case 0x17: { int c = (A >> 7) & 1; A = ((A << 1) | (F & 1)) & 0xFF; F = (F & 0xC4) | c; Cycles += 4; break; }
            case 0x1F: { int c = A & 1; A = ((A >> 1) | ((F & 1) << 7)) & 0xFF; F = (F & 0xC4) | c; Cycles += 4; break; }
            case 0x27:
                {
                    int a = A, corr = 0; bool c = (F & 1) != 0, h = (F & 0x10) != 0, n = (F & 2) != 0;
                    if (h || (a & 0x0F) > 9) corr |= 0x06;
                    if (c || a > 0x99) { corr |= 0x60; c = true; }
                    int res = n ? ((a - corr) & 0xFF) : ((a + corr) & 0xFF);
                    A = res; F = SZP[res] | ((a ^ res) & 0x10) | (n ? 2 : 0) | (c ? 1 : 0);
                    Cycles += 4; break;
                }
            case 0x2F: A = (~A) & 0xFF; F |= 0x12; Cycles += 4; break;
            case 0x37: F = (F & 0xC4) | 0x01; Cycles += 4; break;
            case 0x3F: { int c = F & 1; F = (F & 0xC4) | (c << 4) | (c ^ 1); Cycles += 4; break; }
            case 0x08: { int ta = A, tf = F; A = A2; F = F2; A2 = ta; F2 = tf; Cycles += 4; break; }
            case 0xD9:
                { int t; t=B;B=B2;B2=t; t=C;C=C2;C2=t; t=D;D=D2;D2=t; t=E;E=E2;E2=t; t=H;H=H2;H2=t; t=L;L=L2;L2=t; Cycles += 4; break; }
            case 0xEB: { int td = D, te = E; D = H; E = L; H = td; L = te; Cycles += 4; break; }
            case 0xE3: { int t = Pop16(); Push16((H << 8) | L); H = t >> 8; L = t & 0xFF; Cycles += 19; break; }
            case 0x10: { int e = (sbyte)Fetch8(); B = (B - 1) & 0xFF; if (B != 0) { PC = (PC + e) & 0xFFFF; Cycles += 13; } else Cycles += 8; break; }
            case 0x18: { int e = (sbyte)Fetch8(); PC = (PC + e) & 0xFFFF; Cycles += 12; break; }
            case 0x20: { int e = (sbyte)Fetch8(); if ((F & 0x40) == 0) { PC = (PC + e) & 0xFFFF; Cycles += 12; } else Cycles += 7; break; }
            case 0x28: { int e = (sbyte)Fetch8(); if ((F & 0x40) != 0) { PC = (PC + e) & 0xFFFF; Cycles += 12; } else Cycles += 7; break; }
            case 0x30: { int e = (sbyte)Fetch8(); if ((F & 0x01) == 0) { PC = (PC + e) & 0xFFFF; Cycles += 12; } else Cycles += 7; break; }
            case 0x38: { int e = (sbyte)Fetch8(); if ((F & 0x01) != 0) { PC = (PC + e) & 0xFFFF; Cycles += 12; } else Cycles += 7; break; }
            case 0xC0: case 0xC8: case 0xD0: case 0xD8: case 0xE0: case 0xE8: case 0xF0: case 0xF8:
                if (CheckCond((op >> 3) & 7)) { PC = Pop16(); Cycles += 11; } else Cycles += 5; break;
            case 0xC2: case 0xCA: case 0xD2: case 0xDA: case 0xE2: case 0xEA: case 0xF2: case 0xFA:
                { int a = Fetch16(); if (CheckCond((op >> 3) & 7)) PC = a; Cycles += 10; break; }
            case 0xC4: case 0xCC: case 0xD4: case 0xDC: case 0xE4: case 0xEC: case 0xF4: case 0xFC:
                { int a = Fetch16(); if (CheckCond((op >> 3) & 7)) { Push16(PC); PC = a; Cycles += 17; } else Cycles += 10; break; }
            case 0xC6: case 0xCE: case 0xD6: case 0xDE: case 0xE6: case 0xEE: case 0xF6: case 0xFE:
                ExecAlu((op >> 3) & 7, Fetch8()); Cycles += 7; break;
            case 0xC7: case 0xCF: case 0xD7: case 0xDF: case 0xE7: case 0xEF: case 0xF7: case 0xFF:
                Push16(PC); PC = op & 0x38; Cycles += 11; break;
            case 0xC3: PC = Fetch16(); Cycles += 10; break;
            case 0xC9: PC = Pop16(); Cycles += 10; break;
            case 0xCD: { int a = Fetch16(); Push16(PC); PC = a; Cycles += 17; break; }
            case 0xE9: PC = (H << 8) | L; Cycles += 4; break;
            case 0xF9: SP = (H << 8) | L; Cycles += 6; break;
            case 0xC1: { int w = Pop16(); B = w >> 8; C = w & 0xFF; Cycles += 10; break; }
            case 0xD1: { int w = Pop16(); D = w >> 8; E = w & 0xFF; Cycles += 10; break; }
            case 0xE1: { int w = Pop16(); H = w >> 8; L = w & 0xFF; Cycles += 10; break; }
            case 0xF1: { int w = Pop16(); A = w >> 8; F = w & 0xFF; Cycles += 10; break; }
            case 0xC5: Push16((B << 8) | C); Cycles += 11; break;
            case 0xD5: Push16((D << 8) | E); Cycles += 11; break;
            case 0xE5: Push16((H << 8) | L); Cycles += 11; break;
            case 0xF5: Push16((A << 8) | F); Cycles += 11; break;
            case 0xD3: OutPort(Fetch8(), A); Cycles += 11; break;
            case 0xDB: A = InPort(Fetch8()); Cycles += 11; break;
            case 0xF3: IFF1 = IFF2 = false; Cycles += 4; break;
            case 0xFB: IFF1 = IFF2 = true; EiDelay = true; Cycles += 4; break;
            case 0xCB: ExecCB(); break;
            case 0xDD: ExecIndex(false); break;
            case 0xED: ExecED(); break;
            case 0xFD: ExecIndex(true); break;
            default: Cycles += 4; break;
        }
    }

    private bool AdvanceOneStep()
    {
        bool allowIrq = !EiDelay;
        EiDelay = false;
        int delta;

        if (allowIrq && IFF1 && (VdpStatus & 0x80) != 0 && (VdpRegs[1] & 0x20) != 0)
        {
            if (Halted) { Halted = false; PC = (PC + 1) & 0xFFFF; }
            IFF1 = IFF2 = false;
            Push16(PC);
            PC = 0x0038;
            delta = 13;
        }
        else
        {
            Cycles = 0;
            ExecOp(Fetch8());
            delta = (Cycles > 0) ? Cycles : 4;
        }

        StepAudio(delta);
        TotalCycles += delta;
        ScanlineCycles += delta;

        if (ScanlineCycles >= 228)
        {
            ScanlineCycles -= 228;
            if (CurrentScanline < 192) RenderScanline(CurrentScanline);
            else if (CurrentScanline == 192) VdpStatus |= 0x80;
            CurrentScanline++;
            if (CurrentScanline >= 262) CurrentScanline = 0;
            return true;
        }
        return false;
    }

    public bool RunFrame()
    {
        AudioSamples = 0;
        BreakpointHit = false;
        TempBreakHit = false;

        if (!DebugEnabled && TempBreakAddr < 0)
        {
            int lines = 0;
            while (lines < 262)
            {
                if (AdvanceOneStep()) lines++;
            }
            return false;
        }

        int dbgLines = 0;
        while (dbgLines < 262)
        {
            if (SkipFirstBreak)
            {
                SkipFirstBreak = false;
            }
            else if (CheckBreakpointHit(PC))
            {
                BreakpointHit = true;
                TempBreakHit = (TempBreakAddr == PC && !Breakpoints[PC]);
                LastBreakAddr = PC;
                if (TempBreakAddr == PC) TempBreakAddr = -1;
                return true;
            }
            if (AdvanceOneStep()) dbgLines++;
        }
        return false;
    }
}
'@

if (-not ("Msx1CoreV4" -as [type])) {
    Add-Type -TypeDefinition $csCode -Language CSharp
}
# ============================================================================
# 2. GESTIÓ DE BIOS, DETECCIÓ DE MAPPERS, ÀUDIO I ESTAT EN POWERSHELL
# ============================================================================
$script:Emu             = New-Object Msx1CoreV4
$script:Audio           = New-Object WaveOutPlayerV4([Msx1CoreV4]::SampleRate)
$script:Paused          = $false
$script:BiosLoaded      = "Cap"
$script:RomLoaded       = "Cap"
$script:RomBytes        = $null
$script:ForcedMapper    = -1
$script:ActiveMapper    = 0
$script:MapperNames     = @{ 0 = "Plain"; 1 = "Konami"; 2 = "Konami SCC"; 3 = "ASCII8"; 4 = "ASCII16" }
$script:LastPauseCycles = 0L
$script:LastCycleDelta  = 0L
$script:DebugStatusText = "EXECUCIÓ"
$script:HexSpace        = 0
$script:HexBank         = 0
$script:HexBaseAddr     = 0xC000
$script:VdpUseColors    = $true
$scriptDir              = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

if (-not $script:Audio.IsOpen) {
    Write-Warning ("No s'ha pogut obrir winmm.dll (codi {0}). Continuant sense so." -f $script:Audio.LastError)
}

function Test-Msx1BiosFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 16384 -or $bytes.Length -gt 65536) { return $false }
    return ($bytes[0x0041] -eq 0xC3 -and $bytes[0x0044] -eq 0xC3 -and $bytes[0x0047] -eq 0xC3)
}

function Detect-MsxMapper([byte[]]$Bytes) {
    if ($null -eq $Bytes -or $Bytes.Length -le 32768) { return 0 }

    $hitsScc = 0; $hitsKonami = 0; $hitsAscii8 = 0; $hitsAscii16 = 0
    $hits6000 = 0; $hits7000 = 0
    $pos = 0
    $limit = $Bytes.Length - 3

    while ($pos -lt $limit) {
        $idx = [Array]::IndexOf($Bytes, [byte]0x32, $pos)
        if ($idx -lt 0 -or $idx -gt $limit) { break }
        $addr = [int]$Bytes[$idx + 1] -bor ([int]$Bytes[$idx + 2] -shl 8)
        switch ($addr) {
            0x5000 { $hitsScc++ }
            0x9000 { $hitsScc++ }
            0xB000 { $hitsScc++ }
            0x8000 { $hitsKonami++ }
            0xA000 { $hitsKonami++ }
            0x6800 { $hitsAscii8++ }
            0x7800 { $hitsAscii8++ }
            0x77FF { $hitsAscii16++ }
            0x6000 { $hits6000++ }
            0x7000 { $hits7000++ }
        }
        $pos = $idx + 1
    }

    if ($hitsAscii8 -eq 0 -and $hitsScc -eq 0 -and $hitsKonami -eq 0 -and ($hits6000 + $hits7000) -gt 0) {
        return 4
    }

    $scores = @{
        1 = ($hitsKonami * 4) + $hits6000
        2 = ($hitsScc * 4) + $hits7000
        3 = ($hitsAscii8 * 4) + $hits6000 + $hits7000
        4 = ($hitsAscii16 * 4) + $hits6000 + $hits7000
    }

    $bestType = 0; $bestScore = 0
    foreach ($k in @(2, 1, 3, 4)) {
        if ($scores[$k] -gt $bestScore) { $bestScore = $scores[$k]; $bestType = $k }
    }
    return $bestType
}

function Load-BiosFromFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $isValid = Test-Msx1BiosFile $Path
    Write-Host ("BIOS: {0} ({1} bytes | Vàlida={2})" -f (Split-Path $Path -Leaf), $bytes.Length, $isValid) -ForegroundColor $(if ($isValid) { "Cyan" } else { "Yellow" })

    $script:Audio.ResetQueue()
    $script:Emu.LoadBios($bytes)
    $script:BiosLoaded = Split-Path $Path -Leaf
    $script:LastPauseCycles = 0L; $script:LastCycleDelta = 0L

    $logoPath = Join-Path (Split-Path $Path -Parent) "cbios_logo_msx1.rom"
    if (Test-Path -LiteralPath $logoPath -PathType Leaf) {
        $script:Emu.LoadLogoRom([System.IO.File]::ReadAllBytes($logoPath))
    }
    return $true
}

function Apply-LoadedCartridge {
    if ($null -eq $script:RomBytes) { return }
    $mapper = if ($script:ForcedMapper -ge 0) { $script:ForcedMapper } else { Detect-MsxMapper $script:RomBytes }
    $script:ActiveMapper = $mapper
    $modeTag = if ($script:ForcedMapper -ge 0) { "Manual" } else { "Auto" }
    Write-Host ("Cartutx: {0} ({1} KB) | Mapper: {2} ({3})" -f `
        $script:RomLoaded, [Math]::Round($script:RomBytes.Length / 1024), $script:MapperNames[$mapper], $modeTag) -ForegroundColor Green

    $script:Audio.ResetQueue()
    $script:Emu.LoadCartridge($script:RomBytes, $mapper)
    $script:LastPauseCycles = 0L; $script:LastCycleDelta = 0L
}

function Load-CartridgeFromFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $script:RomBytes  = [System.IO.File]::ReadAllBytes($Path)
    $script:RomLoaded = Split-Path $Path -Leaf
    Apply-LoadedCartridge
}

if ($RomPath -and -not (Test-Path -LiteralPath $RomPath) -and -not [System.IO.Path]::IsPathRooted($RomPath)) {
    $cand = Join-Path $scriptDir $RomPath
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $RomPath = $cand }
}
$resolvedRom = if ($RomPath -and (Test-Path -LiteralPath $RomPath)) { (Resolve-Path -LiteralPath $RomPath).Path } else { "" }

if ([string]::IsNullOrWhiteSpace($BiosPath)) {
    $romFiles = Get-ChildItem -LiteralPath $scriptDir -Filter "*.rom" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -ne $resolvedRom }
    foreach ($f in $romFiles) {
        if (Test-Msx1BiosFile $f.FullName) { $BiosPath = $f.FullName; break }
    }
} elseif (-not (Test-Path -LiteralPath $BiosPath) -and -not [System.IO.Path]::IsPathRooted($BiosPath)) {
    $cand = Join-Path $scriptDir $BiosPath
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $BiosPath = $cand }
}

if ($BiosPath -and (Test-Path -LiteralPath $BiosPath)) {
    [void](Load-BiosFromFile $BiosPath)
} else {
    Write-Warning "Sense BIOS MSX1 vàlida a '$scriptDir'. Fes servir 'Fitxer - Carregar BIOS...' o arrossega-la a la finestra."
}
if ($resolvedRom) { Load-CartridgeFromFile $resolvedRom }

# ============================================================================
# 3. DESENSAMBLADOR Z80 EN POWERSHELL PUR (FASE 1)
# ============================================================================
$script:Z80Regs8     = @("B","C","D","E","H","L","(HL)","A")
$script:Z80AluNames  = @("ADD A,","ADC A,","SUB","SBC A,","AND","XOR","OR","CP")
$script:Z80CondNames = @("NZ","Z","NC","C","PO","PE","P","M")
$script:Z80RotNames  = @("RLC","RRC","RL","RR","SLA","SRA","SLL","SRL")

function Format-SignedDisp([int]$ByteVal) {
    if ($ByteVal -ge 128) { return ("-{0:X2}h" -f (256 - $ByteVal)) }
    return ("+{0:X2}h" -f $ByteVal)
}

function Disassemble-Z80At([int]$Addr) {
    $a0  = $Addr -band 0xFFFF
    $op  = $script:Emu.PeekMem($a0)
    $b1  = $script:Emu.PeekMem(($a0 + 1) -band 0xFFFF)
    $b2  = $script:Emu.PeekMem(($a0 + 2) -band 0xFFFF)
    $b3  = $script:Emu.PeekMem(($a0 + 3) -band 0xFFFF)
    $nn  = $b1 -bor ($b2 -shl 8)
    $len = 1
    $txt = ""

    if ($op -ge 0x40 -and $op -le 0x7F) {
        if ($op -eq 0x76) { $txt = "HALT" }
        else { $txt = "LD {0}, {1}" -f $script:Z80Regs8[($op -shr 3) -band 7], $script:Z80Regs8[$op -band 7] }
    }
    elseif ($op -ge 0x80 -and $op -le 0xBF) {
        $txt = "{0} {1}" -f $script:Z80AluNames[($op -shr 3) -band 7], $script:Z80Regs8[$op -band 7]
    }
    elseif ($op -eq 0xCB) {
        $len = 2
        $x = ($b1 -shr 6) -band 3; $y = ($b1 -shr 3) -band 7; $r = $script:Z80Regs8[$b1 -band 7]
        if ($x -eq 0) { $txt = "{0} {1}" -f $script:Z80RotNames[$y], $r }
        elseif ($x -eq 1) { $txt = "BIT {0}, {1}" -f $y, $r }
        elseif ($x -eq 2) { $txt = "RES {0}, {1}" -f $y, $r }
        else { $txt = "SET {0}, {1}" -f $y, $r }
    }
    elseif ($op -eq 0xDD -or $op -eq 0xFD) {
        $ix  = if ($op -eq 0xDD) { "IX" } else { "IY" }
        $ixh = if ($op -eq 0xDD) { "IXH" } else { "IYH" }
        $ixl = if ($op -eq 0xDD) { "IXL" } else { "IYL" }
        $nn2 = $b2 -bor ($b3 -shl 8)
        if ($b1 -eq 0xCB) {
            $len = 4; $disp = Format-SignedDisp $b2
            $x = ($b3 -shr 6) -band 3; $y = ($b3 -shr 3) -band 7; $rIdx = $b3 -band 7
            $opStr = if ($x -eq 0) { $script:Z80RotNames[$y] } elseif ($x -eq 1) { "BIT $y," } elseif ($x -eq 2) { "RES $y," } else { "SET $y," }
            $txt = "{0} ({1}{2})" -f $opStr, $ix, $disp
            if ($x -ne 1 -and $rIdx -ne 6) { $txt += (", " + $script:Z80Regs8[$rIdx]) }
        }
        else {
            switch ($b1) {
                0x09 { $len = 2; $txt = "ADD $ix, BC" }
                0x19 { $len = 2; $txt = "ADD $ix, DE" }
                0x29 { $len = 2; $txt = "ADD $ix, $ix" }
                0x39 { $len = 2; $txt = "ADD $ix, SP" }
                0x21 { $len = 4; $txt = "LD $ix, {0:X4}h" -f $nn2 }
                0x22 { $len = 4; $txt = "LD ({0:X4}h), $ix" -f $nn2 }
                0x2A { $len = 4; $txt = "LD $ix, ({0:X4}h)" -f $nn2 }
                0x23 { $len = 2; $txt = "INC $ix" }
                0x2B { $len = 2; $txt = "DEC $ix" }
                0x24 { $len = 2; $txt = "INC $ixh" }
                0x25 { $len = 2; $txt = "DEC $ixh" }
                0x26 { $len = 3; $txt = "LD $ixh, {0:X2}h" -f $b2 }
                0x2C { $len = 2; $txt = "INC $ixl" }
                0x2D { $len = 2; $txt = "DEC $ixl" }
                0x2E { $len = 3; $txt = "LD $ixl, {0:X2}h" -f $b2 }
                0x34 { $len = 3; $txt = "INC ($ix{0})" -f (Format-SignedDisp $b2) }
                0x35 { $len = 3; $txt = "DEC ($ix{0})" -f (Format-SignedDisp $b2) }
                0x36 { $len = 4; $txt = "LD ($ix{0}), {1:X2}h" -f (Format-SignedDisp $b2), $b3 }
                0xE1 { $len = 2; $txt = "POP $ix" }
                0xE3 { $len = 2; $txt = "EX (SP), $ix" }
                0xE5 { $len = 2; $txt = "PUSH $ix" }
                0xE9 { $len = 2; $txt = "JP ($ix)" }
                0xF9 { $len = 2; $txt = "LD SP, $ix" }
                default {
                    if (($b1 -band 0xC0) -eq 0x40 -and $b1 -ne 0x76) {
                        $dst = ($b1 -shr 3) -band 7; $src = $b1 -band 7
                        if ($dst -eq 6) { $len = 3; $txt = "LD ($ix{0}), {1}" -f (Format-SignedDisp $b2), $script:Z80Regs8[$src] }
                        elseif ($src -eq 6) { $len = 3; $txt = "LD {0}, ($ix{1})" -f $script:Z80Regs8[$dst], (Format-SignedDisp $b2) }
                        else {
                            $len = 2
                            $dName = if ($dst -eq 4) { $ixh } elseif ($dst -eq 5) { $ixl } else { $script:Z80Regs8[$dst] }
                            $sName = if ($src -eq 4) { $ixh } elseif ($src -eq 5) { $ixl } else { $script:Z80Regs8[$src] }
                            $txt = "LD $dName, $sName"
                        }
                    } elseif (($b1 -band 0xC0) -eq 0x80) {
                        $alu = $script:Z80AluNames[($b1 -shr 3) -band 7]; $src = $b1 -band 7
                        if ($src -eq 6) { $len = 3; $txt = "$alu ($ix{0})" -f (Format-SignedDisp $b2) }
                        else {
                            $len = 2
                            $sName = if ($src -eq 4) { $ixh } elseif ($src -eq 5) { $ixl } else { $script:Z80Regs8[$src] }
                            $txt = "$alu $sName"
                        }
                    } else {
                        $len = 1; $txt = "DB {0:X2}h ; prefix" -f $op
                    }
                }
            }
        }
    }
    elseif ($op -eq 0xED) {
        $len = 2
        $nn2 = $b2 -bor ($b3 -shl 8)
        $ssNames = @("BC","DE","HL","SP")
        if (($b1 -band 0xC7) -eq 0x40) {
            $r = ($b1 -shr 3) -band 7
            $txt = if ($r -eq 6) { "IN (C)" } else { "IN {0}, (C)" -f $script:Z80Regs8[$r] }
        } elseif (($b1 -band 0xC7) -eq 0x41) {
            $r = ($b1 -shr 3) -band 7
            $txt = if ($r -eq 6) { "OUT (C), 0" } else { "OUT (C), {0}" -f $script:Z80Regs8[$r] }
        } elseif (($b1 -band 0xC7) -eq 0x42) {
            $ss = $ssNames[($b1 -shr 4) -band 3]
            $txt = if (($b1 -band 8) -eq 0) { "SBC HL, $ss" } else { "ADC HL, $ss" }
        } else {
            switch ($b1) {
                0x43 { $len = 4; $txt = "LD ({0:X4}h), BC" -f $nn2 }
                0x53 { $len = 4; $txt = "LD ({0:X4}h), DE" -f $nn2 }
                0x63 { $len = 4; $txt = "LD ({0:X4}h), HL" -f $nn2 }
                0x73 { $len = 4; $txt = "LD ({0:X4}h), SP" -f $nn2 }
                0x4B { $len = 4; $txt = "LD BC, ({0:X4}h)" -f $nn2 }
                0x5B { $len = 4; $txt = "LD DE, ({0:X4}h)" -f $nn2 }
                0x6B { $len = 4; $txt = "LD HL, ({0:X4}h)" -f $nn2 }
                0x7B { $len = 4; $txt = "LD SP, ({0:X4}h)" -f $nn2 }
                0x44 { $txt = "NEG" }
                0x45 { $txt = "RETN" }
                0x4D { $txt = "RETI" }
                0x46 { $txt = "IM 0" }
                0x56 { $txt = "IM 1" }
                0x5E { $txt = "IM 2" }
                0x47 { $txt = "LD I, A" }
                0x4F { $txt = "LD R, A" }
                0x57 { $txt = "LD A, I" }
                0x5F { $txt = "LD A, R" }
                0x67 { $txt = "RRD" }
                0x6F { $txt = "RLD" }
                0xA0 { $txt = "LDI" };  0xB0 { $txt = "LDIR" }
                0xA8 { $txt = "LDD" };  0xB8 { $txt = "LDDR" }
                0xA1 { $txt = "CPI" };  0xB1 { $txt = "CPIR" }
                0xA9 { $txt = "CPD" };  0xB9 { $txt = "CPDR" }
                0xA2 { $txt = "INI" };  0xB2 { $txt = "INIR" }
                0xAA { $txt = "IND" };  0xBA { $txt = "INDR" }
                0xA3 { $txt = "OUTI" }; 0xB3 { $txt = "OTIR" }
                0xAB { $txt = "OUTD" }; 0xBB { $txt = "OTDR" }
                default { $txt = "ED {0:X2}h" -f $b1 }
            }
        }
    }
    else {
        switch ($op) {
            0x00 { $txt = "NOP" }
            0x01 { $len = 3; $txt = "LD BC, {0:X4}h" -f $nn }
            0x11 { $len = 3; $txt = "LD DE, {0:X4}h" -f $nn }
            0x21 { $len = 3; $txt = "LD HL, {0:X4}h" -f $nn }
            0x31 { $len = 3; $txt = "LD SP, {0:X4}h" -f $nn }
            0x02 { $txt = "LD (BC), A" }; 0x12 { $txt = "LD (DE), A" }
            0x0A { $txt = "LD A, (BC)" }; 0x1A { $txt = "LD A, (DE)" }
            0x22 { $len = 3; $txt = "LD ({0:X4}h), HL" -f $nn }
            0x2A { $len = 3; $txt = "LD HL, ({0:X4}h)" -f $nn }
            0x32 { $len = 3; $txt = "LD ({0:X4}h), A" -f $nn }
            0x3A { $len = 3; $txt = "LD A, ({0:X4}h)" -f $nn }
            0x03 { $txt = "INC BC" }; 0x13 { $txt = "INC DE" }; 0x23 { $txt = "INC HL" }; 0x33 { $txt = "INC SP" }
            0x0B { $txt = "DEC BC" }; 0x1B { $txt = "DEC DE" }; 0x2B { $txt = "DEC HL" }; 0x3B { $txt = "DEC SP" }
            0x09 { $txt = "ADD HL, BC" }; 0x19 { $txt = "ADD HL, DE" }; 0x29 { $txt = "ADD HL, HL" }; 0x39 { $txt = "ADD HL, SP" }
            0x07 { $txt = "RLCA" }; 0x0F { $txt = "RRCA" }; 0x17 { $txt = "RLA" }; 0x1F { $txt = "RRA" }
            0x27 { $txt = "DAA" }; 0x2F { $txt = "CPL" }; 0x37 { $txt = "SCF" }; 0x3F { $txt = "CCF" }
            0x08 { $txt = "EX AF, AF'" }; 0xD9 { $txt = "EXX" }; 0xEB { $txt = "EX DE, HL" }; 0xE3 { $txt = "EX (SP), HL" }
            0x10 { $len = 2; $rel = if ($b1 -ge 128) { $b1 - 256 } else { $b1 }; $txt = "DJNZ {0:X4}h" -f (($a0 + 2 + $rel) -band 0xFFFF) }
            0x18 { $len = 2; $rel = if ($b1 -ge 128) { $b1 - 256 } else { $b1 }; $txt = "JR {0:X4}h" -f (($a0 + 2 + $rel) -band 0xFFFF) }
            0x20 { $len = 2; $rel = if ($b1 -ge 128) { $b1 - 256 } else { $b1 }; $txt = "JR NZ, {0:X4}h" -f (($a0 + 2 + $rel) -band 0xFFFF) }
            0x28 { $len = 2; $rel = if ($b1 -ge 128) { $b1 - 256 } else { $b1 }; $txt = "JR Z, {0:X4}h" -f (($a0 + 2 + $rel) -band 0xFFFF) }
            0x30 { $len = 2; $rel = if ($b1 -ge 128) { $b1 - 256 } else { $b1 }; $txt = "JR NC, {0:X4}h" -f (($a0 + 2 + $rel) -band 0xFFFF) }
            0x38 { $len = 2; $rel = if ($b1 -ge 128) { $b1 - 256 } else { $b1 }; $txt = "JR C, {0:X4}h" -f (($a0 + 2 + $rel) -band 0xFFFF) }
            0xC3 { $len = 3; $txt = "JP {0:X4}h" -f $nn }
            0xC9 { $txt = "RET" }
            0xCD { $len = 3; $txt = "CALL {0:X4}h" -f $nn }
            0xE9 { $txt = "JP (HL)" }; 0xF9 { $txt = "LD SP, HL" }
            0xC1 { $txt = "POP BC" }; 0xD1 { $txt = "POP DE" }; 0xE1 { $txt = "POP HL" }; 0xF1 { $txt = "POP AF" }
            0xC5 { $txt = "PUSH BC" }; 0xD5 { $txt = "PUSH DE" }; 0xE5 { $txt = "PUSH HL" }; 0xF5 { $txt = "PUSH AF" }
            0xD3 { $len = 2; $txt = "OUT ({0:X2}h), A" -f $b1 }
            0xDB { $len = 2; $txt = "IN A, ({0:X2}h)" -f $b1 }
            0xF3 { $txt = "DI" }; 0xFB { $txt = "EI" }
            default {
                if (($op -band 0xC7) -eq 0x04) { $txt = "INC {0}" -f $script:Z80Regs8[($op -shr 3) -band 7] }
                elseif (($op -band 0xC7) -eq 0x05) { $txt = "DEC {0}" -f $script:Z80Regs8[($op -shr 3) -band 7] }
                elseif (($op -band 0xC7) -eq 0x06) { $len = 2; $txt = "LD {0}, {1:X2}h" -f $script:Z80Regs8[($op -shr 3) -band 7], $b1 }
                elseif (($op -band 0xC7) -eq 0xC0) { $txt = "RET {0}" -f $script:Z80CondNames[($op -shr 3) -band 7] }
                elseif (($op -band 0xC7) -eq 0xC2) { $len = 3; $txt = "JP {0}, {1:X4}h" -f $script:Z80CondNames[($op -shr 3) -band 7], $nn }
                elseif (($op -band 0xC7) -eq 0xC4) { $len = 3; $txt = "CALL {0}, {1:X4}h" -f $script:Z80CondNames[($op -shr 3) -band 7], $nn }
                elseif (($op -band 0xC7) -eq 0xC6) { $len = 2; $txt = "{0} {1:X2}h" -f $script:Z80AluNames[($op -shr 3) -band 7], $b1 }
                elseif (($op -band 0xC7) -eq 0xC7) { $txt = "RST {0:X2}h" -f ($op -band 0x38) }
                else { $txt = "DB {0:X2}h" -f $op }
            }
        }
    }

    $raw = @()
    for ($i = 0; $i -lt $len; $i++) {
        $raw += ("{0:X2}" -f $script:Emu.PeekMem(($a0 + $i) -band 0xFFFF))
    }
    return @{
        Addr   = $a0
        Length = $len
        Bytes  = ($raw -join " ").PadRight(11)
        Text   = $txt
    }
}

# ============================================================================
# 4. MAPA DE TECLAT MSX1 (PPI 8255)
# ============================================================================
$script:KeyMap = @{
    [System.Windows.Forms.Keys]::D0 = @(0, 0x01); [System.Windows.Forms.Keys]::D1 = @(0, 0x02)
    [System.Windows.Forms.Keys]::D2 = @(0, 0x04); [System.Windows.Forms.Keys]::D3 = @(0, 0x08)
    [System.Windows.Forms.Keys]::D4 = @(0, 0x10); [System.Windows.Forms.Keys]::D5 = @(0, 0x20)
    [System.Windows.Forms.Keys]::D6 = @(0, 0x40); [System.Windows.Forms.Keys]::D7 = @(0, 0x80)
    [System.Windows.Forms.Keys]::D8 = @(1, 0x01); [System.Windows.Forms.Keys]::D9 = @(1, 0x02)
    [System.Windows.Forms.Keys]::OemMinus = @(1, 0x04); [System.Windows.Forms.Keys]::Oemplus = @(1, 0x08)
    [System.Windows.Forms.Keys]::OemPipe  = @(1, 0x10); [System.Windows.Forms.Keys]::OemOpenBrackets = @(1, 0x20)
    [System.Windows.Forms.Keys]::OemCloseBrackets = @(1, 0x40); [System.Windows.Forms.Keys]::OemSemicolon = @(1, 0x80)
    [System.Windows.Forms.Keys]::OemQuotes = @(2, 0x02); [System.Windows.Forms.Keys]::Oemcomma = @(2, 0x04)
    [System.Windows.Forms.Keys]::OemPeriod = @(2, 0x08); [System.Windows.Forms.Keys]::OemQuestion = @(2, 0x10)
    [System.Windows.Forms.Keys]::A = @(2, 0x40); [System.Windows.Forms.Keys]::B = @(2, 0x80)
    [System.Windows.Forms.Keys]::C = @(3, 0x01); [System.Windows.Forms.Keys]::D = @(3, 0x02)
    [System.Windows.Forms.Keys]::E = @(3, 0x04); [System.Windows.Forms.Keys]::F = @(3, 0x08)
    [System.Windows.Forms.Keys]::G = @(3, 0x10); [System.Windows.Forms.Keys]::H = @(3, 0x20)
    [System.Windows.Forms.Keys]::I = @(3, 0x40); [System.Windows.Forms.Keys]::J = @(3, 0x80)
    [System.Windows.Forms.Keys]::K = @(4, 0x01); [System.Windows.Forms.Keys]::L = @(4, 0x02)
    [System.Windows.Forms.Keys]::M = @(4, 0x04); [System.Windows.Forms.Keys]::N = @(4, 0x08)
    [System.Windows.Forms.Keys]::O = @(4, 0x10); [System.Windows.Forms.Keys]::P = @(4, 0x20)
    [System.Windows.Forms.Keys]::Q = @(4, 0x40); [System.Windows.Forms.Keys]::R = @(4, 0x80)
    [System.Windows.Forms.Keys]::S = @(5, 0x01); [System.Windows.Forms.Keys]::T = @(5, 0x02)
    [System.Windows.Forms.Keys]::U = @(5, 0x04); [System.Windows.Forms.Keys]::V = @(5, 0x08)
    [System.Windows.Forms.Keys]::W = @(5, 0x10); [System.Windows.Forms.Keys]::X = @(5, 0x20)
    [System.Windows.Forms.Keys]::Y = @(5, 0x40); [System.Windows.Forms.Keys]::Z = @(5, 0x80)
    [System.Windows.Forms.Keys]::ShiftKey   = @(6, 0x01); [System.Windows.Forms.Keys]::ControlKey = @(6, 0x02)
    [System.Windows.Forms.Keys]::Menu       = @(6, 0x04); [System.Windows.Forms.Keys]::Capital    = @(6, 0x08)
    [System.Windows.Forms.Keys]::F1 = @(6, 0x20); [System.Windows.Forms.Keys]::F2 = @(6, 0x40); [System.Windows.Forms.Keys]::F3 = @(6, 0x80)
    [System.Windows.Forms.Keys]::F4 = @(7, 0x01); [System.Windows.Forms.Keys]::F5 = @(7, 0x02)
    [System.Windows.Forms.Keys]::Escape = @(7, 0x04); [System.Windows.Forms.Keys]::Tab  = @(7, 0x08)
    [System.Windows.Forms.Keys]::Pause  = @(7, 0x10); [System.Windows.Forms.Keys]::Back = @(7, 0x20)
    [System.Windows.Forms.Keys]::Return = @(7, 0x80)
    [System.Windows.Forms.Keys]::Space  = @(8, 0x01); [System.Windows.Forms.Keys]::Home   = @(8, 0x02)
    [System.Windows.Forms.Keys]::Insert = @(8, 0x04); [System.Windows.Forms.Keys]::Delete = @(8, 0x08)
    [System.Windows.Forms.Keys]::Left   = @(8, 0x10); [System.Windows.Forms.Keys]::Up     = @(8, 0x20)
    [System.Windows.Forms.Keys]::Down   = @(8, 0x40); [System.Windows.Forms.Keys]::Right  = @(8, 0x80)
}

# ============================================================================
# 5. ESTILS COMUNS I UTILITATS GRÀFIQUES (BLIT + CONTROLS FOSCOS)
# ============================================================================
$script:DbgBg     = [System.Drawing.Color]::FromArgb(24, 26, 32)
$script:DbgPanel  = [System.Drawing.Color]::FromArgb(34, 38, 46)
$script:DbgText   = [System.Drawing.Color]::FromArgb(230, 234, 240)
$script:DbgMuted  = [System.Drawing.Color]::FromArgb(150, 165, 190)
$script:DbgBorder = [System.Drawing.Color]::FromArgb(70, 76, 90)
$script:FontMono  = New-Object System.Drawing.Font("Consolas", 9.5)
$script:FontMonoS = New-Object System.Drawing.Font("Consolas", 8.8)
$script:FontUi    = New-Object System.Drawing.Font("Segoe UI", 9.0)

function New-DevButton([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 26) {
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $Text
    $btn.Location = New-Object System.Drawing.Point($X, $Y)
    $btn.Size = New-Object System.Drawing.Size($W, $H)
    $btn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btn.BackColor = $script:DbgPanel
    $btn.ForeColor = $script:DbgText
    $btn.FlatAppearance.BorderColor = $script:DbgBorder
    $btn.Font = $script:FontUi
    return $btn
}

function Blit-IntBuffer([System.Drawing.Bitmap]$Bmp, [int[]]$Src, [int]$W, [int]$H) {
    $r = New-Object System.Drawing.Rectangle(0, 0, $W, $H)
    $bmpData = $Bmp.LockBits($r, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, $Bmp.PixelFormat)
    [System.Runtime.InteropServices.Marshal]::Copy($Src, 0, $bmpData.Scan0, $Src.Length)
    $Bmp.UnlockBits($bmpData)
}

function Parse-HexInt([string]$Text, [ref]$OutVal) {
    $clean = $Text.Trim() -replace '^(?i)(0x|\$)', '' -replace '(?i)h$', ''
    return [int]::TryParse($clean, [System.Globalization.NumberStyles]::HexNumber, $null, $OutVal)
}

# ============================================================================
# 6. FINESTRA PRINCIPAL WINFORMS I MENÚS
# ============================================================================
$script:Form = New-Object System.Windows.Forms.Form
$script:Form.Text = "MSX1 PowerShell Emulator"
$script:Form.ClientSize = New-Object System.Drawing.Size(512, 408)
$script:Form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$script:Form.MaximizeBox = $false
$script:Form.KeyPreview = $true
$script:Form.AllowDrop = $true

$script:Menu = New-Object System.Windows.Forms.MenuStrip

$mFile   = New-Object System.Windows.Forms.ToolStripMenuItem("Fitxer")
$miBios  = New-Object System.Windows.Forms.ToolStripMenuItem("Carregar BIOS...")
$miCart  = New-Object System.Windows.Forms.ToolStripMenuItem("Carregar Cartutx ROM...")
$miEject = New-Object System.Windows.Forms.ToolStripMenuItem("Expulsar Cartutx")
$miExit  = New-Object System.Windows.Forms.ToolStripMenuItem("Sortir")
[void]$mFile.DropDownItems.AddRange(@($miBios, $miCart, $miEject, $miExit))

$mMach   = New-Object System.Windows.Forms.ToolStripMenuItem("Màquina")
$miReset = New-Object System.Windows.Forms.ToolStripMenuItem("Reset")
$miPause = New-Object System.Windows.Forms.ToolStripMenuItem("Pausa / Continua")
$mi2x    = New-Object System.Windows.Forms.ToolStripMenuItem("Escala 2x (512x384)")
$mi3x    = New-Object System.Windows.Forms.ToolStripMenuItem("Escala 3x (768x576)")
$miDump  = New-Object System.Windows.Forms.ToolStripMenuItem("Bolcar estat CPU/Mapper/Joy a consola")
[void]$mMach.DropDownItems.AddRange(@($miReset, $miPause, $mi2x, $mi3x, $miDump))

$mMapper      = New-Object System.Windows.Forms.ToolStripMenuItem("Mapper")
$miMapAuto    = New-Object System.Windows.Forms.ToolStripMenuItem("Automàtic (Recomanat)")
$miMapAuto.Checked = $true
$miMapPlain   = New-Object System.Windows.Forms.ToolStripMenuItem("Plain (sense mapper)")
$miMapKonami  = New-Object System.Windows.Forms.ToolStripMenuItem("Konami (8 KB)")
$miMapScc     = New-Object System.Windows.Forms.ToolStripMenuItem("Konami SCC (8 KB + Àudio SCC)")
$miMapAscii8  = New-Object System.Windows.Forms.ToolStripMenuItem("ASCII8 (8 KB)")
$miMapAscii16 = New-Object System.Windows.Forms.ToolStripMenuItem("ASCII16 (16 KB)")
$script:MapperMenuItems = @($miMapAuto, $miMapPlain, $miMapKonami, $miMapScc, $miMapAscii8, $miMapAscii16)
[void]$mMapper.DropDownItems.AddRange($script:MapperMenuItems)

$mAudio   = New-Object System.Windows.Forms.ToolStripMenuItem("Àudio")
$miMute   = New-Object System.Windows.Forms.ToolStripMenuItem("Silenciar (Mute)")
$miMute.CheckOnClick = $true
$miVol25  = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 25%")
$miVol50  = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 50%")
$miVol75  = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 75% (Per defecte)")
$miVol100 = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 100%")
[void]$mAudio.DropDownItems.AddRange(@($miMute, $miVol25, $miVol50, $miVol75, $miVol100))

$mDev       = New-Object System.Windows.Forms.ToolStripMenuItem("Desenvolupador")
$miDevOpen  = New-Object System.Windows.Forms.ToolStripMenuItem("Depurador Z80 (F8)")
$miDevHex   = New-Object System.Windows.Forms.ToolStripMenuItem("Visor Hexadecimal / Poke (F6)")
$miDevVdp   = New-Object System.Windows.Forms.ToolStripMenuItem("Inspector Visual VDP TMS9918A (F7)")
$miDevSep   = New-Object System.Windows.Forms.ToolStripSeparator
$miDevCont  = New-Object System.Windows.Forms.ToolStripMenuItem("Pausa / Continua (F5)")
$miDevInto  = New-Object System.Windows.Forms.ToolStripMenuItem("Pas d'instrucció - Step Into (F11)")
$miDevOver  = New-Object System.Windows.Forms.ToolStripMenuItem("Saltar subrutina - Step Over (F10)")
$miDevFrame = New-Object System.Windows.Forms.ToolStripMenuItem("Avançar 1 fotograma - Step Frame (F12)")
$miDevBpPc  = New-Object System.Windows.Forms.ToolStripMenuItem("Alternar Breakpoint a PC (F9)")
[void]$mDev.DropDownItems.AddRange(@($miDevOpen, $miDevHex, $miDevVdp, $miDevSep, $miDevCont, $miDevInto, $miDevOver, $miDevFrame, $miDevBpPc))

[void]$script:Menu.Items.AddRange(@($mFile, $mMach, $mMapper, $mAudio, $mDev))
$script:Form.MainMenuStrip = $script:Menu
$script:Form.Controls.Add($script:Menu)

$script:PictureBox = New-Object System.Windows.Forms.PictureBox
$script:PictureBox.Location = New-Object System.Drawing.Point(0, $script:Menu.Height)
$script:PictureBox.Size = New-Object System.Drawing.Size(512, 384)
$script:Form.Controls.Add($script:PictureBox)

$script:Bitmap = New-Object System.Drawing.Bitmap(256, 192, [System.Drawing.Imaging.PixelFormat]::Format32bppRgb)

$script:PictureBox.Add_Paint({
    param($s, $e)
    $e.Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
    $e.Graphics.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $e.Graphics.DrawImage($script:Bitmap, $script:PictureBox.ClientRectangle)
})

function Blit-Screen {
    Blit-IntBuffer $script:Bitmap $script:Emu.FrameBuffer 256 192
    $script:PictureBox.Invalidate()
}

# ============================================================================
# 7. FINESTRA NO MODAL: DEPURADOR Z80 (FASE 1)
# ============================================================================
$script:DebugForm = New-Object System.Windows.Forms.Form
$script:DebugForm.Text = "Depurador Z80 — MSX1 PowerShell"
$script:DebugForm.ClientSize = New-Object System.Drawing.Size(790, 560)
$script:DebugForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedToolWindow
$script:DebugForm.BackColor = $script:DbgBg
$script:DebugForm.ForeColor = $script:DbgText
$script:DebugForm.KeyPreview = $true

$btnDbgRun   = New-DevButton "Continua (F5)" 10 10 105 28
$btnDbgPause = New-DevButton "Pausa"         120 10 62 28
$btnDbgInto  = New-DevButton "Into (F11)"    187 10 85 28
$btnDbgOver  = New-DevButton "Over (F10)"    277 10 85 28
$btnDbgFrame = New-DevButton "Frame (F12)"   367 10 92 28
$btnDbgReset = New-DevButton "Reset"         464 10 60 28

$script:LblDbgStatus = New-Object System.Windows.Forms.Label
$script:LblDbgStatus.Location = New-Object System.Drawing.Point(535, 14)
$script:LblDbgStatus.Size = New-Object System.Drawing.Size(245, 22)
$script:LblDbgStatus.Font = New-Object System.Drawing.Font("Consolas", 9.5, [System.Drawing.FontStyle]::Bold)
$script:LblDbgStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$script:LblDbgStatus.Text = "EXECUCIÓ"
$script:LblDbgStatus.ForeColor = [System.Drawing.Color]::LightGreen

$lblDisTitle = New-Object System.Windows.Forms.Label
$lblDisTitle.Text = "Desensamblador Z80 (doble clic o F9 = alternar Breakpoint)"
$lblDisTitle.Location = New-Object System.Drawing.Point(10, 48)
$lblDisTitle.Size = New-Object System.Drawing.Size(460, 18)
$lblDisTitle.Font = $script:FontUi
$lblDisTitle.ForeColor = $script:DbgMuted

$script:LstDisasm = New-Object System.Windows.Forms.ListBox
$script:LstDisasm.Location = New-Object System.Drawing.Point(10, 68)
$script:LstDisasm.Size = New-Object System.Drawing.Size(460, 326)
$script:LstDisasm.Font = $script:FontMono
$script:LstDisasm.BackColor = $script:DbgPanel
$script:LstDisasm.ForeColor = $script:DbgText
$script:LstDisasm.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LstDisasm.IntegralHeight = $false

$lblBpTitle = New-Object System.Windows.Forms.Label
$lblBpTitle.Text = "Breakpoints (Adreça Hex + Banc opcional: -1 = qualsevol banc)"
$lblBpTitle.Location = New-Object System.Drawing.Point(10, 404)
$lblBpTitle.Size = New-Object System.Drawing.Size(460, 18)
$lblBpTitle.Font = $script:FontUi
$lblBpTitle.ForeColor = $script:DbgMuted

$script:TxtBpAddr = New-Object System.Windows.Forms.TextBox
$script:TxtBpAddr.Location = New-Object System.Drawing.Point(10, 426)
$script:TxtBpAddr.Size = New-Object System.Drawing.Size(76, 24)
$script:TxtBpAddr.Font = $script:FontMono
$script:TxtBpAddr.BackColor = $script:DbgPanel
$script:TxtBpAddr.ForeColor = $script:DbgText
$script:TxtBpAddr.Text = "4000"

$script:TxtBpBank = New-Object System.Windows.Forms.TextBox
$script:TxtBpBank.Location = New-Object System.Drawing.Point(92, 426)
$script:TxtBpBank.Size = New-Object System.Drawing.Size(42, 24)
$script:TxtBpBank.Font = $script:FontMono
$script:TxtBpBank.BackColor = $script:DbgPanel
$script:TxtBpBank.ForeColor = $script:DbgText
$script:TxtBpBank.Text = "-1"

$btnBpAdd   = New-DevButton "+ Afegir" 142 424 76 28
$btnBpDel   = New-DevButton "Treure"   224 424 70 28
$btnBpClear = New-DevButton "Netejar"  300 424 74 28

$script:LstBp = New-Object System.Windows.Forms.ListBox
$script:LstBp.Location = New-Object System.Drawing.Point(10, 456)
$script:LstBp.Size = New-Object System.Drawing.Size(460, 94)
$script:LstBp.Font = $script:FontMonoS
$script:LstBp.BackColor = $script:DbgPanel
$script:LstBp.ForeColor = [System.Drawing.Color]::FromArgb(255, 190, 120)
$script:LstBp.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LstBp.IntegralHeight = $false

$lblRegsTitle = New-Object System.Windows.Forms.Label
$lblRegsTitle.Text = "Registres CPU Z80A i Flags"
$lblRegsTitle.Location = New-Object System.Drawing.Point(482, 48)
$lblRegsTitle.Size = New-Object System.Drawing.Size(298, 18)
$lblRegsTitle.Font = $script:FontUi
$lblRegsTitle.ForeColor = $script:DbgMuted

$script:LblRegs = New-Object System.Windows.Forms.Label
$script:LblRegs.Location = New-Object System.Drawing.Point(482, 68)
$script:LblRegs.Size = New-Object System.Drawing.Size(298, 182)
$script:LblRegs.Font = $script:FontMonoS
$script:LblRegs.BackColor = $script:DbgPanel
$script:LblRegs.ForeColor = $script:DbgText
$script:LblRegs.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LblRegs.Padding = New-Object System.Windows.Forms.Padding(8, 6, 6, 6)

$lblSysTitle = New-Object System.Windows.Forms.Label
$lblSysTitle.Text = "MMU (Eslots), Mapper i Cicles"
$lblSysTitle.Location = New-Object System.Drawing.Point(482, 258)
$lblSysTitle.Size = New-Object System.Drawing.Size(298, 18)
$lblSysTitle.Font = $script:FontUi
$lblSysTitle.ForeColor = $script:DbgMuted

$script:LblSys = New-Object System.Windows.Forms.Label
$script:LblSys.Location = New-Object System.Drawing.Point(482, 278)
$script:LblSys.Size = New-Object System.Drawing.Size(298, 116)
$script:LblSys.Font = $script:FontMonoS
$script:LblSys.BackColor = $script:DbgPanel
$script:LblSys.ForeColor = [System.Drawing.Color]::FromArgb(145, 225, 255)
$script:LblSys.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LblSys.Padding = New-Object System.Windows.Forms.Padding(8, 6, 6, 6)

$lblStackTitle = New-Object System.Windows.Forms.Label
$lblStackTitle.Text = "Pila (Stack - SP)"
$lblStackTitle.Location = New-Object System.Drawing.Point(482, 404)
$lblStackTitle.Size = New-Object System.Drawing.Size(298, 18)
$lblStackTitle.Font = $script:FontUi
$lblStackTitle.ForeColor = $script:DbgMuted

$script:LstStack = New-Object System.Windows.Forms.ListBox
$script:LstStack.Location = New-Object System.Drawing.Point(482, 424)
$script:LstStack.Size = New-Object System.Drawing.Size(298, 126)
$script:LstStack.Font = $script:FontMonoS
$script:LstStack.BackColor = $script:DbgPanel
$script:LstStack.ForeColor = $script:DbgText
$script:LstStack.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LstStack.IntegralHeight = $false

$script:DebugForm.Controls.AddRange(@(
    $btnDbgRun, $btnDbgPause, $btnDbgInto, $btnDbgOver, $btnDbgFrame, $btnDbgReset, $script:LblDbgStatus,
    $lblDisTitle, $script:LstDisasm, $lblBpTitle, $script:TxtBpAddr, $script:TxtBpBank, $btnBpAdd, $btnBpDel, $btnBpClear, $script:LstBp,
    $lblRegsTitle, $script:LblRegs, $lblSysTitle, $script:LblSys, $lblStackTitle, $script:LstStack
))

# ============================================================================
# 8. FINESTRA NO MODAL: VISOR HEXADECIMAL AMB POKE EN CALENT (FASE 2)
# ============================================================================
$script:HexForm = New-Object System.Windows.Forms.Form
$script:HexForm.Text = "Visor Hexadecimal & MMU — MSX1 PowerShell (F6)"
$script:HexForm.ClientSize = New-Object System.Drawing.Size(735, 488)
$script:HexForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedToolWindow
$script:HexForm.BackColor = $script:DbgBg
$script:HexForm.ForeColor = $script:DbgText
$script:HexForm.KeyPreview = $true

# Barra superior d'eslots i mapper (MMU en temps real)
$script:LblHexMmu = New-Object System.Windows.Forms.Label
$script:LblHexMmu.Location = New-Object System.Drawing.Point(10, 8)
$script:LblHexMmu.Size = New-Object System.Drawing.Size(715, 24)
$script:LblHexMmu.Font = $script:FontMonoS
$script:LblHexMmu.BackColor = $script:DbgPanel
$script:LblHexMmu.ForeColor = [System.Drawing.Color]::FromArgb(145, 225, 255)
$script:LblHexMmu.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LblHexMmu.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$script:LblHexMmu.Padding = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)

# Controls de selecció d'espai, banc i navegació
$lblSpace = New-Object System.Windows.Forms.Label
$lblSpace.Text = "Espai:"
$lblSpace.Location = New-Object System.Drawing.Point(10, 44)
$lblSpace.Size = New-Object System.Drawing.Size(42, 20)
$lblSpace.Font = $script:FontUi
$lblSpace.ForeColor = $script:DbgMuted

$script:CmbHexSpace = New-Object System.Windows.Forms.ComboBox
$script:CmbHexSpace.Location = New-Object System.Drawing.Point(54, 41)
$script:CmbHexSpace.Size = New-Object System.Drawing.Size(172, 24)
$script:CmbHexSpace.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$script:CmbHexSpace.BackColor = $script:DbgPanel
$script:CmbHexSpace.ForeColor = $script:DbgText
$script:CmbHexSpace.Font = $script:FontUi
[void]$script:CmbHexSpace.Items.AddRange(@(
    "Z80 Lògic (64 KB)",
    "RAM Eslot 3 (64 KB)",
    "VRAM TMS9918A (16 KB)",
    "Banc Cartutx (8 KB)",
    "BIOS Eslot 0 (32 KB)"
))
$script:CmbHexSpace.SelectedIndex = 0

$lblBank = New-Object System.Windows.Forms.Label
$lblBank.Text = "Banc:"
$lblBank.Location = New-Object System.Drawing.Point(234, 44)
$lblBank.Size = New-Object System.Drawing.Size(38, 20)
$lblBank.Font = $script:FontUi
$lblBank.ForeColor = $script:DbgMuted

$script:NumHexBank = New-Object System.Windows.Forms.NumericUpDown
$script:NumHexBank.Location = New-Object System.Drawing.Point(274, 41)
$script:NumHexBank.Size = New-Object System.Drawing.Size(52, 24)
$script:NumHexBank.Minimum = 0
$script:NumHexBank.Maximum = 7
$script:NumHexBank.Enabled = $false
$script:NumHexBank.BackColor = $script:DbgPanel
$script:NumHexBank.ForeColor = $script:DbgText
$script:NumHexBank.Font = $script:FontMonoS

$lblGoto = New-Object System.Windows.Forms.Label
$lblGoto.Text = "Anar a:"
$lblGoto.Location = New-Object System.Drawing.Point(336, 44)
$lblGoto.Size = New-Object System.Drawing.Size(46, 20)
$lblGoto.Font = $script:FontUi
$lblGoto.ForeColor = $script:DbgMuted

$script:TxtHexGoto = New-Object System.Windows.Forms.TextBox
$script:TxtHexGoto.Location = New-Object System.Drawing.Point(384, 41)
$script:TxtHexGoto.Size = New-Object System.Drawing.Size(64, 24)
$script:TxtHexGoto.Font = $script:FontMono
$script:TxtHexGoto.BackColor = $script:DbgPanel
$script:TxtHexGoto.ForeColor = $script:DbgText
$script:TxtHexGoto.Text = "C000"

$btnHexGoto = New-DevButton "Anar"     454 40 50 26
$btnHexPrev = New-DevButton "< -256"   510 40 62 26
$btnHexNext = New-DevButton "+256 >"   576 40 62 26
$btnHexRef  = New-DevButton "Refresca" 644 40 81 26

# Capçalera de columnes i llista hexadecimal (16 files x 16 bytes = 256 bytes/pàgina)
$lblHexHeader = New-Object System.Windows.Forms.Label
$lblHexHeader.Text = "ADDR   00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F   ASCII"
$lblHexHeader.Location = New-Object System.Drawing.Point(12, 74)
$lblHexHeader.Size = New-Object System.Drawing.Size(710, 18)
$lblHexHeader.Font = $script:FontMono
$lblHexHeader.ForeColor = [System.Drawing.Color]::FromArgb(130, 180, 255)

$script:LstHex = New-Object System.Windows.Forms.ListBox
$script:LstHex.Location = New-Object System.Drawing.Point(10, 94)
$script:LstHex.Size = New-Object System.Drawing.Size(715, 316)
$script:LstHex.Font = $script:FontMono
$script:LstHex.BackColor = $script:DbgPanel
$script:LstHex.ForeColor = $script:DbgText
$script:LstHex.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LstHex.IntegralHeight = $false

# Barra inferior de Poke en calent
$lblPokeAddr = New-Object System.Windows.Forms.Label
$lblPokeAddr.Text = "Poke Addr (Hex):"
$lblPokeAddr.Location = New-Object System.Drawing.Point(10, 424)
$lblPokeAddr.Size = New-Object System.Drawing.Size(102, 20)
$lblPokeAddr.Font = $script:FontUi
$lblPokeAddr.ForeColor = $script:DbgMuted

$script:TxtPokeAddr = New-Object System.Windows.Forms.TextBox
$script:TxtPokeAddr.Location = New-Object System.Drawing.Point(114, 421)
$script:TxtPokeAddr.Size = New-Object System.Drawing.Size(66, 24)
$script:TxtPokeAddr.Font = $script:FontMono
$script:TxtPokeAddr.BackColor = $script:DbgPanel
$script:TxtPokeAddr.ForeColor = $script:DbgText
$script:TxtPokeAddr.Text = "C000"

$lblPokeVal = New-Object System.Windows.Forms.Label
$lblPokeVal.Text = "Bytes Hex (p.ex. 41 o 00 FF 2A):"
$lblPokeVal.Location = New-Object System.Drawing.Point(190, 424)
$lblPokeVal.Size = New-Object System.Drawing.Size(186, 20)
$lblPokeVal.Font = $script:FontUi
$lblPokeVal.ForeColor = $script:DbgMuted

$script:TxtPokeVal = New-Object System.Windows.Forms.TextBox
$script:TxtPokeVal.Location = New-Object System.Drawing.Point(378, 421)
$script:TxtPokeVal.Size = New-Object System.Drawing.Size(182, 24)
$script:TxtPokeVal.Font = $script:FontMono
$script:TxtPokeVal.BackColor = $script:DbgPanel
$script:TxtPokeVal.ForeColor = [System.Drawing.Color]::FromArgb(255, 215, 110)
$script:TxtPokeVal.Text = "00"

$btnHexPoke = New-DevButton "Aplicar Poke" 568 420 157 26

$script:LblPokeStatus = New-Object System.Windows.Forms.Label
$script:LblPokeStatus.Location = New-Object System.Drawing.Point(10, 454)
$script:LblPokeStatus.Size = New-Object System.Drawing.Size(715, 22)
$script:LblPokeStatus.Font = $script:FontUi
$script:LblPokeStatus.ForeColor = $script:DbgMuted
$script:LblPokeStatus.Text = "Consell: fes clic a qualsevol fila per omplir l'adreça de Poke. Suporta seqüències de bytes separats per espais."

$script:HexForm.Controls.AddRange(@(
    $script:LblHexMmu, $lblSpace, $script:CmbHexSpace, $lblBank, $script:NumHexBank,
    $lblGoto, $script:TxtHexGoto, $btnHexGoto, $btnHexPrev, $btnHexNext, $btnHexRef,
    $lblHexHeader, $script:LstHex, $lblPokeAddr, $script:TxtPokeAddr, $lblPokeVal,
    $script:TxtPokeVal, $btnHexPoke, $script:LblPokeStatus
))

# ============================================================================
# 9. FINESTRA NO MODAL: INSPECTOR VISUAL VDP TMS9918A (FASE 2)
# ============================================================================
$script:VdpForm = New-Object System.Windows.Forms.Form
$script:VdpForm.Text = "Inspector Visual VDP TMS9918A — MSX1 PowerShell (F7)"
$script:VdpForm.ClientSize = New-Object System.Drawing.Size(580, 610)
$script:VdpForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedToolWindow
$script:VdpForm.BackColor = $script:DbgBg
$script:VdpForm.ForeColor = $script:DbgText
$script:VdpForm.KeyPreview = $true

# Panell d'estat dels registres R0-R7 i adreces base
$script:LblVdpInfo = New-Object System.Windows.Forms.Label
$script:LblVdpInfo.Location = New-Object System.Drawing.Point(10, 10)
$script:LblVdpInfo.Size = New-Object System.Drawing.Size(560, 82)
$script:LblVdpInfo.Font = $script:FontMonoS
$script:LblVdpInfo.BackColor = $script:DbgPanel
$script:LblVdpInfo.ForeColor = [System.Drawing.Color]::FromArgb(145, 225, 255)
$script:LblVdpInfo.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LblVdpInfo.Padding = New-Object System.Windows.Forms.Padding(8, 5, 6, 5)

$script:TabVdp = New-Object System.Windows.Forms.TabControl
$script:TabVdp.Location = New-Object System.Drawing.Point(10, 100)
$script:TabVdp.Size = New-Object System.Drawing.Size(560, 500)
$script:TabVdp.Font = $script:FontUi

# Pestanya 1: Pattern Table (Tiles)
$tabPatt = New-Object System.Windows.Forms.TabPage("Pattern Table (Tiles)")
$tabPatt.BackColor = $script:DbgBg
$tabPatt.ForeColor = $script:DbgText

$script:ChkVdpColors = New-Object System.Windows.Forms.CheckBox
$script:ChkVdpColors.Text = "Mostrar colors reals del VDP (desmarca per veure en blanc/negre)"
$script:ChkVdpColors.Checked = $true
$script:ChkVdpColors.Location = New-Object System.Drawing.Point(18, 8)
$script:ChkVdpColors.Size = New-Object System.Drawing.Size(440, 22)
$script:ChkVdpColors.ForeColor = $script:DbgText

$btnVdpRef1 = New-DevButton "Refresca" 466 6 70 24

$script:PicPattern = New-Object System.Windows.Forms.PictureBox
$script:PicPattern.Location = New-Object System.Drawing.Point(18, 36)
$script:PicPattern.Size = New-Object System.Drawing.Size(512, 384)
$script:PicPattern.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

$script:LblPattHover = New-Object System.Windows.Forms.Label
$script:LblPattHover.Location = New-Object System.Drawing.Point(18, 428)
$script:LblPattHover.Size = New-Object System.Drawing.Size(512, 22)
$script:LblPattHover.Font = $script:FontMonoS
$script:LblPattHover.ForeColor = [System.Drawing.Color]::Gold
$script:LblPattHover.Text = "Passa el ratolí sobre un tile per inspeccionar-ne el codi i l'adreça VRAM."

$tabPatt.Controls.AddRange(@($script:ChkVdpColors, $btnVdpRef1, $script:PicPattern, $script:LblPattHover))

# Pestanya 2: Name Table (Mapa de fons)
$tabName = New-Object System.Windows.Forms.TabPage("Name Table (Fons)")
$tabName.BackColor = $script:DbgBg
$tabName.ForeColor = $script:DbgText

$lblNameDesc = New-Object System.Windows.Forms.Label
$lblNameDesc.Text = "Mapa de fons net (sense sprites, visible fins i tot amb pantalla apagada R1 bit 6)"
$lblNameDesc.Location = New-Object System.Drawing.Point(18, 10)
$lblNameDesc.Size = New-Object System.Drawing.Size(445, 20)
$lblNameDesc.ForeColor = $script:DbgMuted

$btnVdpRef2 = New-DevButton "Refresca" 466 6 70 24

$script:PicNameTable = New-Object System.Windows.Forms.PictureBox
$script:PicNameTable.Location = New-Object System.Drawing.Point(18, 36)
$script:PicNameTable.Size = New-Object System.Drawing.Size(512, 384)
$script:PicNameTable.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

$script:LblNameHover = New-Object System.Windows.Forms.Label
$script:LblNameHover.Location = New-Object System.Drawing.Point(18, 428)
$script:LblNameHover.Size = New-Object System.Drawing.Size(512, 22)
$script:LblNameHover.Font = $script:FontMonoS
$script:LblNameHover.ForeColor = [System.Drawing.Color]::Gold
$script:LblNameHover.Text = "Passa el ratolí sobre el mapa per veure fila, columna, codi de tile i adreça VRAM."

$tabName.Controls.AddRange(@($lblNameDesc, $btnVdpRef2, $script:PicNameTable, $script:LblNameHover))

# Pestanya 3: Sprites (32 SAT + Atles visual)
$tabSpr = New-Object System.Windows.Forms.TabPage("Sprites (32 SAT)")
$tabSpr.BackColor = $script:DbgBg
$tabSpr.ForeColor = $script:DbgText

$script:PicSprites = New-Object System.Windows.Forms.PictureBox
$script:PicSprites.Location = New-Object System.Drawing.Point(10, 8)
$script:PicSprites.Size = New-Object System.Drawing.Size(384, 192)
$script:PicSprites.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

$lblSprLegend = New-Object System.Windows.Forms.Label
$lblSprLegend.Location = New-Object System.Drawing.Point(404, 10)
$lblSprLegend.Size = New-Object System.Drawing.Size(138, 150)
$lblSprLegend.Font = $script:FontUi
$lblSprLegend.ForeColor = $script:DbgMuted
$lblSprLegend.Text = "Atles 8x4 (Sprites 0..31)`r`n`r`nVora vermella:`r`nOcult per límit >4 sprites/scanline.`r`n`r`nGris:`r`nDesprés de Y=D0h."

$btnVdpRef3 = New-DevButton "Refresca" 404 174 132 26

$script:LvSprites = New-Object System.Windows.Forms.ListView
$script:LvSprites.Location = New-Object System.Drawing.Point(10, 210)
$script:LvSprites.Size = New-Object System.Drawing.Size(532, 248)
$script:LvSprites.View = [System.Windows.Forms.View]::Details
$script:LvSprites.FullRowSelect = $true
$script:LvSprites.BackColor = $script:DbgPanel
$script:LvSprites.ForeColor = $script:DbgText
$script:LvSprites.Font = $script:FontMonoS
[void]$script:LvSprites.Columns.Add("#", 34)
[void]$script:LvSprites.Columns.Add("Y raw", 52)
[void]$script:LvSprites.Columns.Add("Top Y", 52)
[void]$script:LvSprites.Columns.Add("X", 48)
[void]$script:LvSprites.Columns.Add("Pat", 46)
[void]$script:LvSprites.Columns.Add("Col", 42)
[void]$script:LvSprites.Columns.Add("EC", 34)
[void]$script:LvSprites.Columns.Add("Estat", 198)

# Preomple 32 files reutilitzables per evitar parpelleig en refrescar
for ($i = 0; $i -lt 32; $i++) {
    $it = New-Object System.Windows.Forms.ListViewItem(("{0:D2}" -f $i))
    for ($c = 0; $c -lt 7; $c++) { [void]$it.SubItems.Add("-") }
    [void]$script:LvSprites.Items.Add($it)
}

$tabSpr.Controls.AddRange(@($script:PicSprites, $lblSprLegend, $btnVdpRef3, $script:LvSprites))

[void]$script:TabVdp.TabPages.AddRange(@($tabPatt, $tabName, $tabSpr))
$script:VdpForm.Controls.AddRange(@($script:LblVdpInfo, $script:TabVdp))

# Bitmaps dedicats per a l'Inspector VDP
$script:BmpPattern = New-Object System.Drawing.Bitmap(256, 192, [System.Drawing.Imaging.PixelFormat]::Format32bppRgb)
$script:BmpName    = New-Object System.Drawing.Bitmap(256, 192, [System.Drawing.Imaging.PixelFormat]::Format32bppRgb)
$script:BmpSprites = New-Object System.Drawing.Bitmap(128, 64,  [System.Drawing.Imaging.PixelFormat]::Format32bppRgb)

$script:PicPattern.Add_Paint({
    param($s, $e)
    $e.Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
    $e.Graphics.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $e.Graphics.DrawImage($script:BmpPattern, $script:PicPattern.ClientRectangle)
})
$script:PicNameTable.Add_Paint({
    param($s, $e)
    $e.Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
    $e.Graphics.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $e.Graphics.DrawImage($script:BmpName, $script:PicNameTable.ClientRectangle)
})
$script:PicSprites.Add_Paint({
    param($s, $e)
    $e.Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
    $e.Graphics.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $e.Graphics.DrawImage($script:BmpSprites, $script:PicSprites.ClientRectangle)
})

# ============================================================================
# 10. FUNCIONS D'ACTUALITZACIÓ DE LES FINESTRES DE DESENVOLUPADOR (FASE 1 + 2)
# ============================================================================
function Refresh-BreakpointList {
    $script:LstBp.BeginUpdate()
    $script:LstBp.Items.Clear()
    $addrs = $script:Emu.GetBreakpointAddresses()
    foreach ($a in $addrs) {
        $bk = $script:Emu.BreakpointBanks[$a]
        $bkTxt = if ($bk -lt 0) { "Qualsevol banc" } else { "Banc $bk" }
        [void]$script:LstBp.Items.Add(("0x{0:X4}  [{1}]" -f $a, $bkTxt))
    }
    $script:LstBp.EndUpdate()
}

function Update-DebuggerView([string]$StatusOverride = "") {
    if (-not $script:DebugForm.Visible) { return }
    if ($StatusOverride) { $script:DebugStatusText = $StatusOverride }
    elseif ($script:Paused) { $script:DebugStatusText = "PAUSAT" }
    else { $script:DebugStatusText = "EXECUCIÓ" }

    $script:LblDbgStatus.Text = $script:DebugStatusText
    $script:LblDbgStatus.ForeColor = if ($script:DebugStatusText -like "BREAKPOINT*") {
        [System.Drawing.Color]::Tomato
    } elseif ($script:Paused) {
        [System.Drawing.Color]::Gold
    } else {
        [System.Drawing.Color]::LightGreen
    }

    $e = $script:Emu
    $f = $e.F
    $fl = "{0}{1}-{2}-{3}{4}{5}" -f `
        $(if (($f -band 0x80) -ne 0) {"S"} else {"."}),
        $(if (($f -band 0x40) -ne 0) {"Z"} else {"."}),
        $(if (($f -band 0x10) -ne 0) {"H"} else {"."}),
        $(if (($f -band 0x04) -ne 0) {"P"} else {"."}),
        $(if (($f -band 0x02) -ne 0) {"N"} else {"."}),
        $(if (($f -band 0x01) -ne 0) {"C"} else {"."})

    $script:LblRegs.Text = @(
        ("PC: {0:X4}    SP:  {1:X4}" -f $e.PC, $e.SP)
        ("AF: {0:X2}{1:X2}    AF': {2:X2}{3:X2}" -f $e.A, $e.F, $e.A2, $e.F2)
        ("BC: {0:X2}{1:X2}    BC': {2:X2}{3:X2}" -f $e.B, $e.C, $e.B2, $e.C2)
        ("DE: {0:X2}{1:X2}    DE': {2:X2}{3:X2}" -f $e.D, $e.E, $e.D2, $e.E2)
        ("HL: {0:X2}{1:X2}    HL': {2:X2}{3:X2}" -f $e.H, $e.L, $e.H2, $e.L2)
        ("IX: {0:X4}    IY:  {1:X4}" -f $e.IX, $e.IY)
        ("I:  {0:X2}      R:   {1:X2}" -f $e.I, $e.R)
        ("Flags: [{0}]" -f $fl)
        ("IFF1:{0} IFF2:{1} HALT:{2}" -f [int]$e.IFF1, [int]$e.IFF2, [int]$e.Halted)
    ) -join "`r`n"

    $a8 = $e.PortA8
    $p0 = $a8 -band 3; $p1 = ($a8 -shr 2) -band 3; $p2 = ($a8 -shr 4) -band 3; $p3 = ($a8 -shr 6) -band 3
    $mb = $e.MapperBanks
    $curBank = $e.GetBankForAddr($e.PC)
    $bkInfo = if ($curBank -ge 0) { "Banc PC: $curBank" } else { "Banc PC: -" }
    $script:LblSys.Text = @(
        ("Port A8: {0:X2}h [S{1} S{2} S{3} S{4}]" -f $a8, $p0, $p1, $p2, $p3)
        ("Mapper:  {0} [{1},{2},{3},{4}]" -f $script:MapperNames[$script:ActiveMapper], $mb[0], $mb[1], $mb[2], $mb[3])
        ("{0} | VDP R1:{1:X2} R7:{2:X2}" -f $bkInfo, $e.VdpRegs[1], $e.VdpRegs[7])
        ("Scanline: {0:D3}/262 (Cyc:{1:D3})" -f $e.CurrentScanline, $e.ScanlineCycles)
        ("Delta: +{0} cyc" -f $script:LastCycleDelta)
        ("Total: {0:N0} cyc" -f $e.TotalCycles)
    ) -join "`r`n"

    $script:LstDisasm.BeginUpdate()
    $script:LstDisasm.Items.Clear()
    $cur = $e.PC
    for ($i = 0; $i -lt 19; $i++) {
        $d = Disassemble-Z80At $cur
        $pcMark = if ($i -eq 0) { ">>" } else { "  " }
        $bpMark = if ($e.Breakpoints[$cur]) { "*" } else { " " }
        [void]$script:LstDisasm.Items.Add(("{0}{1} {2:X4}  {3} {4}" -f $pcMark, $bpMark, $d.Addr, $d.Bytes, $d.Text))
        $cur = ($cur + $d.Length) -band 0xFFFF
    }
    $script:LstDisasm.EndUpdate()

    $script:LstStack.BeginUpdate()
    $script:LstStack.Items.Clear()
    for ($i = 0; $i -lt 8; $i++) {
        $sa = ($e.SP + ($i * 2)) -band 0xFFFF
        $w  = $e.PeekMem($sa) -bor ($e.PeekMem(($sa + 1) -band 0xFFFF) -shl 8)
        $mark = if ($i -eq 0) { " <- SP" } else { "" }
        [void]$script:LstStack.Items.Add(("{0:X4}: {1:X4}{2}" -f $sa, $w, $mark))
    }
    $script:LstStack.EndUpdate()
}

function Update-HexView {
    if (-not $script:HexForm.Visible) { return }
    $e = $script:Emu

    # Actualitza límits de bancs i barra MMU
    $maxBanks = [Math]::Max(1, $e.GetAvailableCartBanks())
    $script:NumHexBank.Maximum = $maxBanks - 1
    if ($script:HexBank -ge $maxBanks) { $script:HexBank = 0; $script:NumHexBank.Value = 0 }

    $a8 = $e.PortA8
    $p0 = $a8 -band 3; $p1 = ($a8 -shr 2) -band 3; $p2 = ($a8 -shr 4) -band 3; $p3 = ($a8 -shr 6) -band 3
    $mb = $e.MapperBanks
    $sccTag = if ($e.SccActive) { " | SCC:ON" } else { "" }
    $script:LblHexMmu.Text = ("Port A8={0:X2}h  [0000:S{1} | 4000:S{2} | 8000:S{3} | C000:S{4}]   Mapper {5} [{6},{7},{8},{9}]{10}" -f `
        $a8, $p0, $p1, $p2, $p3, $script:MapperNames[$script:ActiveMapper], $mb[0], $mb[1], $mb[2], $mb[3], $sccTag)

    $spaceSize = $e.GetSpaceSize($script:HexSpace)
    $maxBase = [Math]::Max(0, $spaceSize - 256)
    $script:HexBaseAddr = [Math]::Min($maxBase, [Math]::Max(0, ($script:HexBaseAddr -band 0xFFF0)))

    $data = $e.ReadMemoryRange($script:HexSpace, $script:HexBank, $script:HexBaseAddr, 256)
    $selIdx = $script:LstHex.SelectedIndex

    $script:LstHex.BeginUpdate()
    $script:LstHex.Items.Clear()

    for ($row = 0; $row -lt 16; $row++) {
        $off = $row * 16
        if ($off -ge $data.Length) { break }
        $rowAddr = $script:HexBaseAddr + $off
        $sbHex   = New-Object System.Text.StringBuilder
        $sbAscii = New-Object System.Text.StringBuilder

        for ($col = 0; $col -lt 16; $col++) {
            if ($col -eq 8) { [void]$sbHex.Append(" ") }
            if (($off + $col) -lt $data.Length) {
                $b = [int]$data[$off + $col]
                [void]$sbHex.AppendFormat("{0:X2} ", $b)
                if ($b -ge 32 -and $b -le 126) { [void]$sbAscii.Append([char]$b) }
                else { [void]$sbAscii.Append('.') }
            } else {
                [void]$sbHex.Append("   ")
                [void]$sbAscii.Append(" ")
            }
        }
        [void]$script:LstHex.Items.Add(("{0:X4}:  {1}  {2}" -f $rowAddr, $sbHex.ToString(), $sbAscii.ToString()))
    }

    if ($selIdx -ge 0 -and $selIdx -lt $script:LstHex.Items.Count) { $script:LstHex.SelectedIndex = $selIdx }
    $script:LstHex.EndUpdate()
}

function Update-VdpView {
    if (-not $script:VdpForm.Visible) { return }
    $e = $script:Emu
    $r = $e.VdpRegs
    $mode  = $e.GetVdpMode()
    $addrs = $e.GetVdpTableAddresses()
    $st    = $e.VdpStatus

    $scrOn  = if (($r[1] -band 0x40) -ne 0) { "ON" } else { "OFF" }
    $irqOn  = if (($r[1] -band 0x20) -ne 0) { "ON" } else { "OFF" }
    $sprSz  = if (($r[1] -band 0x02) -ne 0) { "16x16" } else { "8x8" }
    $sprMag = if (($r[1] -band 0x01) -ne 0) { "2x" } else { "1x" }
    $fInt   = if (($st -band 0x80) -ne 0) { "INT" } else { "---" }
    $f5S    = if (($st -band 0x40) -ne 0) { "5S(#$($st -band 31))" } else { "5S:NO" }
    $fCol   = if (($st -band 0x20) -ne 0) { "COL:SI" } else { "COL:NO" }

    $script:LblVdpInfo.Text = @(
        ("Mode: SCREEN {0} | Vídeo:{1} | IRQ:{2} | Sprites:{3} (MAG {4})" -f $mode, $scrOn, $irqOn, $sprSz, $sprMag)
        ("Status:{0:X2}h [{1} | {2} | {3}]  BG:{4} FG:{5}" -f $st, $fInt, $f5S, $fCol, ($r[7] -band 15), (($r[7] -shr 4) -band 15))
        ("R0:{0:X2} R1:{1:X2} R2:{2:X2} R3:{3:X2} R4:{4:X2} R5:{5:X2} R6:{6:X2} R7:{7:X2}" -f $r[0], $r[1], $r[2], $r[3], $r[4], $r[5], $r[6], $r[7])
        ("VRAM -> NAME:{0:X4} COLOR:{1:X4} PATT:{2:X4} SAT:{3:X4} SPT:{4:X4}" -f $addrs[0], $addrs[1], $addrs[2], $addrs[3], $addrs[4])
    ) -join "`r`n"

    # Renderitza només la pestanya visible per minimitzar ús de CPU
    $tabIdx = $script:TabVdp.SelectedIndex
    if ($tabIdx -eq 0) {
        $e.RenderPatternTable($script:VdpUseColors)
        Blit-IntBuffer $script:BmpPattern $e.PatternBuffer 256 192
        $script:PicPattern.Invalidate()
    }
    elseif ($tabIdx -eq 1) {
        $e.RenderNameTableView()
        Blit-IntBuffer $script:BmpName $e.NameTableBuffer 256 192
        $script:PicNameTable.Invalidate()
    }
    else {
        $e.RenderSpritesPreview()
        Blit-IntBuffer $script:BmpSprites $e.SpriteAtlasBuffer 128 64
        $script:PicSprites.Invalidate()

        $script:LvSprites.BeginUpdate()
        for ($i = 0; $i -lt 32; $i++) {
            $info = $e.GetSpriteInfo($i) # [rawY, topY, sx, pat, col, ec, status]
            $item = $script:LvSprites.Items[$i]
            $item.SubItems[1].Text = "{0:X2}h" -f $info[0]
            $item.SubItems[2].Text = "{0}" -f $info[1]
            $item.SubItems[3].Text = "{0}" -f $info[2]
            $item.SubItems[4].Text = "{0:X2}h" -f $info[3]
            $item.SubItems[5].Text = "{0}" -f $info[4]
            $item.SubItems[6].Text = if ($info[5] -ne 0) { "-32" } else { "-" }

            switch ($info[6]) {
                0 { $item.SubItems[7].Text = "Visible";            $item.ForeColor = $script:DbgText }
                1 { $item.SubItems[7].Text = "Ocult (Y=D0h)";      $item.ForeColor = [System.Drawing.Color]::Gray }
                2 { $item.SubItems[7].Text = "OVERFLOW (>4/línia)"; $item.ForeColor = [System.Drawing.Color]::Tomato }
                3 { $item.SubItems[7].Text = "Transparent (Col 0)"; $item.ForeColor = [System.Drawing.Color]::DarkKhaki }
            }
        }
        $script:LvSprites.EndUpdate()
    }
}

function Update-AllDevWindows([string]$StatusOverride = "") {
    Update-DebuggerView $StatusOverride
    Update-HexView
    Update-VdpView
}

# ============================================================================
# 11. ACCIONS DEL DEPURADOR, VISOR HEXADECIMAL I INSPECTOR VDP
# ============================================================================
function Open-DebuggerWindow {
    if (-not $script:DebugForm.Visible) {
        $script:DebugForm.Location = New-Object System.Drawing.Point(($script:Form.Right + 8), $script:Form.Top)
        $script:DebugForm.Show()
    } else { $script:DebugForm.BringToFront() }
    Refresh-BreakpointList
    Update-DebuggerView
}

function Open-HexWindow {
    if (-not $script:HexForm.Visible) {
        $script:HexForm.Location = New-Object System.Drawing.Point(($script:Form.Left), ($script:Form.Bottom + 8))
        $script:HexForm.Show()
    } else { $script:HexForm.BringToFront() }
    Update-HexView
}

function Open-VdpWindow {
    if (-not $script:VdpForm.Visible) {
        $script:VdpForm.Location = New-Object System.Drawing.Point(($script:Form.Right + 24), ($script:Form.Top + 24))
        $script:VdpForm.Show()
    } else { $script:VdpForm.BringToFront() }
    Update-VdpView
}

function Invoke-DebugPause([string]$Reason = "PAUSAT") {
    $script:Paused = $true
    $script:Audio.ResetQueue()
    $script:LastCycleDelta = $script:Emu.TotalCycles - $script:LastPauseCycles
    $script:LastPauseCycles = $script:Emu.TotalCycles
    Blit-Screen
    Update-AllDevWindows $Reason
}

function Invoke-DebugContinue {
    $script:Emu.TempBreakAddr = -1
    if ($script:Emu.Breakpoints[$script:Emu.PC]) { $script:Emu.SkipFirstBreak = $true }
    $script:LastPauseCycles = $script:Emu.TotalCycles
    $script:Paused = $false
    Update-AllDevWindows "EXECUCIÓ"
}

function Invoke-DebugStepInto {
    if (-not $script:Paused) { Invoke-DebugPause "PAUSAT"; return }
    $script:Audio.ResetQueue()
    $delta = $script:Emu.StepInstruction()
    $script:LastCycleDelta = $delta
    $script:LastPauseCycles = $script:Emu.TotalCycles
    Blit-Screen
    Update-AllDevWindows "PAUSAT (Step Into)"
}

function Invoke-DebugStepOver {
    if (-not $script:Paused) { Invoke-DebugPause "PAUSAT"; return }
    $target = $script:Emu.GetStepOverTarget($script:Emu.PC)
    if ($target -lt 0) {
        Invoke-DebugStepInto
    } else {
        $script:Emu.TempBreakAddr = $target
        $script:Emu.SkipFirstBreak = $true
        $script:LastPauseCycles = $script:Emu.TotalCycles
        $script:Paused = $false
        Update-DebuggerView ("STEP OVER -> 0x{0:X4}" -f $target)
    }
}

function Invoke-DebugStepFrame {
    $script:Paused = $true
    $script:Audio.ResetQueue()
    if ($script:Emu.Breakpoints[$script:Emu.PC]) { $script:Emu.SkipFirstBreak = $true }
    $before = $script:Emu.TotalCycles
    $hit = $script:Emu.StepFrame()
    $script:LastCycleDelta = $script:Emu.TotalCycles - $before
    $script:LastPauseCycles = $script:Emu.TotalCycles
    Blit-Screen
    if ($hit) { Update-AllDevWindows ("BREAKPOINT 0x{0:X4}" -f $script:Emu.LastBreakAddr) }
    else { Update-AllDevWindows "PAUSAT (Step Frame)" }
}

function Toggle-BreakpointAt([int]$Addr, [int]$Bank = -1) {
    $a = $Addr -band 0xFFFF
    if ($script:Emu.Breakpoints[$a]) { $script:Emu.ClearBreakpoint($a) }
    else { $script:Emu.SetBreakpoint($a, $Bank) }
    Refresh-BreakpointList
    Update-DebuggerView
}

function Handle-DebugShortcut([System.Windows.Forms.Keys]$Key, [bool]$FromDevForm) {
    switch ($Key) {
        ([System.Windows.Forms.Keys]::F6)  { Open-HexWindow; return $true }
        ([System.Windows.Forms.Keys]::F7)  { Open-VdpWindow; return $true }
        ([System.Windows.Forms.Keys]::F8)  { Open-DebuggerWindow; return $true }
        ([System.Windows.Forms.Keys]::F9)  {
            $addr = $script:Emu.PC
            if ($FromDevForm -and $script:DebugForm.Visible -and $script:LstDisasm.SelectedItem -and ($script:LstDisasm.SelectedItem -match '([0-9A-F]{4})')) {
                $addr = [Convert]::ToInt32($Matches[1], 16)
            }
            Toggle-BreakpointAt $addr -1
            return $true
        }
        ([System.Windows.Forms.Keys]::F10) { Invoke-DebugStepOver; return $true }
        ([System.Windows.Forms.Keys]::F11) { Invoke-DebugStepInto; return $true }
        ([System.Windows.Forms.Keys]::F12) { Invoke-DebugStepFrame; return $true }
        ([System.Windows.Forms.Keys]::F5)  {
            if ($FromDevForm -or $script:Paused -or $script:DebugForm.Visible) {
                if ($script:Paused) { Invoke-DebugContinue } else { Invoke-DebugPause "PAUSAT" }
                return $true
            }
            return $false
        }
        default { return $false }
    }
}

# --- Events del Depurador Z80 ---
$btnDbgRun.Add_Click({ Invoke-DebugContinue })
$btnDbgPause.Add_Click({ Invoke-DebugPause "PAUSAT" })
$btnDbgInto.Add_Click({ Invoke-DebugStepInto })
$btnDbgOver.Add_Click({ Invoke-DebugStepOver })
$btnDbgFrame.Add_Click({ Invoke-DebugStepFrame })
$btnDbgReset.Add_Click({
    $script:Audio.ResetQueue(); $script:Emu.Reset()
    $script:LastPauseCycles = 0L; $script:LastCycleDelta = 0L
    Blit-Screen; Update-AllDevWindows
})
$script:LstDisasm.Add_DoubleClick({
    if ($script:LstDisasm.SelectedItem -and ($script:LstDisasm.SelectedItem -match '([0-9A-F]{4})')) {
        Toggle-BreakpointAt ([Convert]::ToInt32($Matches[1], 16)) -1
    }
})
$btnBpAdd.Add_Click({
    $addr = 0
    if (Parse-HexInt $script:TxtBpAddr.Text ([ref]$addr)) {
        $bank = -1
        [void][int]::TryParse($script:TxtBpBank.Text.Trim(), [ref]$bank)
        $script:Emu.SetBreakpoint(($addr -band 0xFFFF), $bank)
        Refresh-BreakpointList; Update-DebuggerView
    }
})
$btnBpDel.Add_Click({
    if ($script:LstBp.SelectedItem -and ($script:LstBp.SelectedItem -match '0x([0-9A-F]{4})')) {
        $script:Emu.ClearBreakpoint([Convert]::ToInt32($Matches[1], 16))
        Refresh-BreakpointList; Update-DebuggerView
    }
})
$btnBpClear.Add_Click({ $script:Emu.ClearAllBreakpoints(); Refresh-BreakpointList; Update-DebuggerView })

# --- Events del Visor Hexadecimal ---
$script:CmbHexSpace.Add_SelectedIndexChanged({
    $script:HexSpace = $script:CmbHexSpace.SelectedIndex
    $script:NumHexBank.Enabled = ($script:HexSpace -eq 3)
    $script:HexBaseAddr = switch ($script:HexSpace) {
        0 { 0xC000 }
        1 { 0xC000 }
        default { 0x0000 }
    }
    $script:TxtHexGoto.Text = "{0:X4}" -f $script:HexBaseAddr
    $script:TxtPokeAddr.Text = "{0:X4}" -f $script:HexBaseAddr
    Update-HexView
})
$script:NumHexBank.Add_ValueChanged({
    $script:HexBank = [int]$script:NumHexBank.Value
    Update-HexView
})
$btnHexGoto.Add_Click({
    $addr = 0
    if (Parse-HexInt $script:TxtHexGoto.Text ([ref]$addr)) {
        $script:HexBaseAddr = $addr -band 0xFFF0
        $script:TxtPokeAddr.Text = "{0:X4}" -f $addr
        Update-HexView
    }
})
$btnHexPrev.Add_Click({
    $script:HexBaseAddr = [Math]::Max(0, $script:HexBaseAddr - 256)
    $script:TxtHexGoto.Text = "{0:X4}" -f $script:HexBaseAddr
    Update-HexView
})
$btnHexNext.Add_Click({
    $maxBase = [Math]::Max(0, $script:Emu.GetSpaceSize($script:HexSpace) - 256)
    $script:HexBaseAddr = [Math]::Min($maxBase, $script:HexBaseAddr + 256)
    $script:TxtHexGoto.Text = "{0:X4}" -f $script:HexBaseAddr
    Update-HexView
})
$btnHexRef.Add_Click({ Update-HexView })
$script:LstHex.Add_SelectedIndexChanged({
    if ($script:LstHex.SelectedItem -and ($script:LstHex.SelectedItem -match '^([0-9A-F]{4}):')) {
        $script:TxtPokeAddr.Text = $Matches[1]
    }
})
$btnHexPoke.Add_Click({
    $addr = 0
    if (-not (Parse-HexInt $script:TxtPokeAddr.Text ([ref]$addr))) {
        $script:LblPokeStatus.ForeColor = [System.Drawing.Color]::Tomato
        $script:LblPokeStatus.Text = "Error: adreça hexadecimal invàlida."
        return
    }
    $tokens = ($script:TxtPokeVal.Text.Trim() -split '[\s,;]+') | Where-Object { $_ -ne "" }
    if ($tokens.Count -eq 0) { return }

    $written = 0; $failed = 0
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $bv = 0
        if (-not (Parse-HexInt $tokens[$i] ([ref]$bv)) -or $bv -lt 0 -or $bv -gt 255) {
            $script:LblPokeStatus.ForeColor = [System.Drawing.Color]::Tomato
            $script:LblPokeStatus.Text = "Error: byte '$($tokens[$i])' fora de rang (00..FF)."
            return
        }
        if ($script:Emu.PokeMemory($script:HexSpace, $script:HexBank, ($addr + $i), [byte]$bv)) { $written++ }
        else { $failed++ }
    }

    if ($written -gt 0 -and $failed -eq 0) {
        $script:LblPokeStatus.ForeColor = [System.Drawing.Color]::LightGreen
        $script:LblPokeStatus.Text = ("Poke OK: {0} byte(s) escrits a partir de 0x{1:X4}." -f $written, $addr)
    } else {
        $script:LblPokeStatus.ForeColor = [System.Drawing.Color]::Gold
        $script:LblPokeStatus.Text = ("Poke parcial/denegat ({0} OK, {1} protegits - ROM/BIOS no escrivible a Z80)." -f $written, $failed)
    }
    Update-AllDevWindows
})

# --- Events de l'Inspector Visual VDP ---
$script:ChkVdpColors.Add_CheckedChanged({
    $script:VdpUseColors = $script:ChkVdpColors.Checked
    Update-VdpView
})
$script:TabVdp.Add_SelectedIndexChanged({ Update-VdpView })
$btnVdpRef1.Add_Click({ Update-VdpView })
$btnVdpRef2.Add_Click({ Update-VdpView })
$btnVdpRef3.Add_Click({ Update-VdpView })

$script:PicPattern.Add_MouseMove({
    param($s, $e)
    $mx = [Math]::Max(0, [Math]::Min(255, [int]($e.X / 2)))
    $my = [Math]::Max(0, [Math]::Min(191, [int]($e.Y / 2)))
    $col  = $mx -shr 3
    $row  = $my -shr 3
    $bank = $row -shr 3
    $tile = (($row -band 7) * 32) + $col
    $mode = $script:Emu.GetVdpMode()
    $addrs = $script:Emu.GetVdpTableAddresses()
    if ($mode -ne 2 -and $bank -gt 0) {
        $script:LblPattHover.Text = "SCREEN $mode només utilitza el Banc 0 (tiles 0x00..0xFF)."
    } else {
        $pAddr = if ($mode -eq 2) { ($addrs[2] + ((($bank -shl 8) -bor $tile) * 8)) -band 0x3FFF } else { ($addrs[2] + ($tile * 8)) -band 0x3FFF }
        $script:LblPattHover.Text = ("Banc:{0} | Tile:0x{1:X2} ({1}) | VRAM Patt:0x{2:X4}" -f $bank, $tile, $pAddr)
    }
})

$script:PicNameTable.Add_MouseMove({
    param($s, $e)
    $mx = [Math]::Max(0, [Math]::Min(255, [int]($e.X / 2)))
    $my = [Math]::Max(0, [Math]::Min(191, [int]($e.Y / 2)))
    $mode  = $script:Emu.GetVdpMode()
    $addrs = $script:Emu.GetVdpTableAddresses()
    $row   = $my -shr 3
    if ($mode -eq 0) {
        if ($mx -lt 8 -or $mx -ge 248) { $script:LblNameHover.Text = "Marge lateral (SCREEN 0: 40x24)"; return }
        $col  = [int](($mx - 8) / 6)
        $addr = ($addrs[0] + ($row * 40) + $col) -band 0x3FFF
    } else {
        $col  = $mx -shr 3
        $addr = ($addrs[0] + ($row * 32) + $col) -band 0x3FFF
    }
    $ch = [int]$script:Emu.VRAM[$addr]
    $asc = if ($ch -ge 32 -and $ch -le 126) { [char]$ch } else { '.' }
    $script:LblNameHover.Text = ("Col:{0:D2} Fila:{1:D2} | Tile:0x{2:X2} ({2}) '{3}' | VRAM Name:0x{4:X4}" -f $col, $row, $ch, $asc, $addr)
})

# Gestió uniforme de tecles i tancament no destructiu per a les 3 finestres dev
foreach ($df in @($script:DebugForm, $script:HexForm, $script:VdpForm)) {
    $df.Add_KeyDown({
        param($s, $e)
        if (Handle-DebugShortcut $e.KeyCode $true) {
            $e.Handled = $true
            $e.SuppressKeyPress = $true
        }
    })
    $df.Add_FormClosing({
        param($s, $e)
        if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
            $e.Cancel = $true
            $s.Hide()
        }
    })
}

# ============================================================================
# 12. EVENTS DELS MENÚS PRINCIPALS, DRAG & DROP I TECLAT
# ============================================================================
function Set-MapperSelection([int]$Mode, [System.Windows.Forms.ToolStripMenuItem]$SelectedItem) {
    foreach ($it in $script:MapperMenuItems) { $it.Checked = ($it -eq $SelectedItem) }
    $script:ForcedMapper = $Mode
    if ($null -ne $script:RomBytes) { Apply-LoadedCartridge; Update-AllDevWindows }
}

$miBios.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "MSX1 BIOS (*.rom)|*.rom|Tots els fitxers (*.*)|*.*"
    $ofd.InitialDirectory = $scriptDir
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [void](Load-BiosFromFile $ofd.FileName); Update-AllDevWindows }
})
$miCart.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "Cartutx MSX1 (*.rom)|*.rom|Tots els fitxers (*.*)|*.*"
    $ofd.InitialDirectory = $scriptDir
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Load-CartridgeFromFile $ofd.FileName; Update-AllDevWindows }
})
$miEject.Add_Click({
    $script:Audio.ResetQueue(); $script:Emu.ClearCartridge(); $script:Emu.Reset()
    $script:RomBytes = $null; $script:RomLoaded = "Cap"; $script:ActiveMapper = 0
    Update-AllDevWindows
})
$miExit.Add_Click({ $script:Form.Close() })
$miReset.Add_Click({ $script:Audio.ResetQueue(); $script:Emu.Reset(); $script:LastPauseCycles = 0L; $script:LastCycleDelta = 0L; Update-AllDevWindows })
$miPause.Add_Click({ if ($script:Paused) { Invoke-DebugContinue } else { Invoke-DebugPause "PAUSAT" } })
$mi2x.Add_Click({ $script:PictureBox.Size = New-Object System.Drawing.Size(512, 384); $script:Form.ClientSize = New-Object System.Drawing.Size(512, (384 + $script:Menu.Height)) })
$mi3x.Add_Click({ $script:PictureBox.Size = New-Object System.Drawing.Size(768, 576); $script:Form.ClientSize = New-Object System.Drawing.Size(768, (576 + $script:Menu.Height)) })

$miMapAuto.Add_Click({ Set-MapperSelection -1 $miMapAuto })
$miMapPlain.Add_Click({ Set-MapperSelection 0 $miMapPlain })
$miMapKonami.Add_Click({ Set-MapperSelection 1 $miMapKonami })
$miMapScc.Add_Click({ Set-MapperSelection 2 $miMapScc })
$miMapAscii8.Add_Click({ Set-MapperSelection 3 $miMapAscii8 })
$miMapAscii16.Add_Click({ Set-MapperSelection 4 $miMapAscii16 })

$miMute.Add_Click({ $script:Emu.AudioMuted = $miMute.Checked })
$miVol25.Add_Click({ $script:Emu.AudioVolume = 0.25 })
$miVol50.Add_Click({ $script:Emu.AudioVolume = 0.50 })
$miVol75.Add_Click({ $script:Emu.AudioVolume = 0.75 })
$miVol100.Add_Click({ $script:Emu.AudioVolume = 1.00 })

$miDevOpen.Add_Click({ Open-DebuggerWindow })
$miDevHex.Add_Click({ Open-HexWindow })
$miDevVdp.Add_Click({ Open-VdpWindow })
$miDevCont.Add_Click({ if ($script:Paused) { Invoke-DebugContinue } else { Invoke-DebugPause "PAUSAT" } })
$miDevInto.Add_Click({ Invoke-DebugStepInto })
$miDevOver.Add_Click({ Invoke-DebugStepOver })
$miDevFrame.Add_Click({ Invoke-DebugStepFrame })
$miDevBpPc.Add_Click({ Toggle-BreakpointAt $script:Emu.PC -1 })

$miDump.Add_Click({
    $b = $script:Emu.MapperBanks
    Write-Host ("PC=0x{0:X4} A8=0x{1:X2} | Mapper={2} Bancs=[{3},{4},{5},{6}] | Joy1=0x{7:X2} Joy2=0x{8:X2} | BPs={9}" -f `
        $script:Emu.PC, $script:Emu.PortA8, $script:MapperNames[$script:ActiveMapper], $b[0], $b[1], $b[2], $b[3], `
        $script:Emu.JoyState[0], $script:Emu.JoyState[1], $script:Emu.BreakpointCount) -ForegroundColor Magenta
})

$script:Form.Add_DragEnter({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy }
})
$script:Form.Add_DragDrop({
    param($s, $e)
    $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    if ($files.Length -gt 0) {
        if (Test-Msx1BiosFile $files[0]) { [void](Load-BiosFromFile $files[0]) }
        else { Load-CartridgeFromFile $files[0] }
        Update-AllDevWindows
    }
})

$script:Form.Add_KeyDown({
    param($s, $e)
    if (Handle-DebugShortcut $e.KeyCode $false) {
        $e.Handled = $true
        $e.SuppressKeyPress = $true
        return
    }
    $entry = $script:KeyMap[$e.KeyCode]
    if ($null -ne $entry) {
        $script:Emu.KeyMatrix[$entry[0]] = [byte]($script:Emu.KeyMatrix[$entry[0]] -band (-bnot $entry[1]) -band 0xFF)
    }
    $e.SuppressKeyPress = $true
})
$script:Form.Add_KeyUp({
    param($s, $e)
    $entry = $script:KeyMap[$e.KeyCode]
    if ($null -ne $entry) {
        $script:Emu.KeyMatrix[$entry[0]] = [byte]($script:Emu.KeyMatrix[$entry[0]] -bor $entry[1])
    }
})

$script:Form.Show()

# ============================================================================
# 13. BUCLE PRINCIPAL (60 FPS + XINPUT + REFRESC D'INSPECTORS A 4 HZ)
# ============================================================================
$sw          = [System.Diagnostics.Stopwatch]::StartNew()
$fpsTimer    = [System.Diagnostics.Stopwatch]::StartNew()
$devTimer    = [System.Diagnostics.Stopwatch]::StartNew()
$framesInSec = 0
$padCount    = 0

try {
    while ($script:Form.Visible) {
        $frameStart = $sw.Elapsed.TotalMilliseconds
        $padCount = [XInputBridgeV4]::Poll($script:Emu.JoyState)

        if (-not $script:Paused) {
            $hit = $script:Emu.RunFrame()
            if ($script:Audio.IsOpen -and $script:Emu.AudioSamples -gt 0) {
                $script:Audio.Submit($script:Emu.AudioBuffer, $script:Emu.AudioSamples)
            }
            if ($hit) {
                $reason = if ($script:Emu.TempBreakHit) { "PAUSAT (Step Over)" } else { "BREAKPOINT 0x{0:X4}" -f $script:Emu.LastBreakAddr }
                if (-not $script:DebugForm.Visible) { Open-DebuggerWindow }
                Invoke-DebugPause $reason
            } else {
                Blit-Screen
            }
        } else {
            [System.Threading.Thread]::Sleep(15)
        }

        [System.Windows.Forms.Application]::DoEvents()

        # Refresc en viu dels inspectors oberts a 4 Hz mentre l'emulador corre
        if (-not $script:Paused -and $devTimer.ElapsedMilliseconds -ge 250) {
            if ($script:DebugForm.Visible) { Update-DebuggerView }
            if ($script:HexForm.Visible)   { Update-HexView }
            if ($script:VdpForm.Visible)   { Update-VdpView }
            $devTimer.Restart()
        }

        $framesInSec++
        if ($fpsTimer.ElapsedMilliseconds -ge 500) {
            $fps = if ($script:Paused) { 0.0 } else { [Math]::Round($framesInSec / ($fpsTimer.ElapsedMilliseconds / 1000.0), 1) }
            $mapInfo = if ($null -ne $script:RomBytes) { $script:MapperNames[$script:ActiveMapper] } else { "BASIC" }
            $padInfo = if ($padCount -gt 0) { " | PAD:$padCount" } else { "" }
            $dbgInfo = if ($script:Paused) { " | PAUSA" } elseif ($script:Emu.BreakpointCount -gt 0) { " | BP:$($script:Emu.BreakpointCount)" } else { "" }
            $script:Form.Text = "MSX1 PS | {0} FPS | {1}{2}{3} | {4}" -f $fps, $mapInfo, $padInfo, $dbgInfo, $script:RomLoaded
            $framesInSec = 0
            $fpsTimer.Restart()
        }

        if (-not $script:Paused) {
            $queued = $script:Audio.GetQueuedCount()
            $elapsed = $sw.Elapsed.TotalMilliseconds - $frameStart
            if ($queued -ge 4 -and $elapsed -lt 16.0) {
                [System.Threading.Thread]::Sleep([int](16.0 - $elapsed))
            } elseif ($elapsed -lt 15.0 -and -not $script:Audio.IsOpen) {
                [System.Threading.Thread]::Sleep([int](15.0 - $elapsed))
            }
        }
    }
} finally {
    foreach ($df in @($script:DebugForm, $script:HexForm, $script:VdpForm)) {
        if ($df -and -not $df.IsDisposed) { $df.Dispose() }
    }
    $script:Audio.Dispose()
    $script:Bitmap.Dispose()
    $script:BmpPattern.Dispose()
    $script:BmpName.Dispose()
    $script:BmpSprites.Dispose()
}