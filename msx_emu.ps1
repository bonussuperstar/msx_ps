#Requires -Version 5.1
<#
.SYNOPSIS
    Emulador d'MSX1 (Z80A + TMS9918A + PSG AY-3-8910 + Konami SCC + Mappers + XInput) en PowerShell i .NET.
    Codi generat amb assistència de Gemini.
#>
param(
    [string]$BiosPath = "",
    [string]$RomPath  = ""
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ============================================================================
# 1. NUCLI COMPILAT .NET: Z80A + TMS9918A + PSG + KONAMI SCC + MAPPERS + XINPUT
#    Compatible amb C# 5.0 (Windows PowerShell 5.1 i PowerShell 7)
# ============================================================================
$csCode = @'
using System;
using System.Runtime.InteropServices;
using System.Threading;

public class XInputBridgeV2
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

    private static int dllVersion = -1; // -1=sense provar, 0=cap, 14, 13, 91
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

    // Omple JoyState[0..1] (actiu a nivell baix per PSG Reg 14) i retorna el nombre de pads connectats
    public static int Poll(byte[] joyState)
    {
        int connected = 0;
        for (uint i = 0; i < 2; i++)
        {
            XINPUT_STATE st;
            if (GetStateSafe(i, out st) == 0)
            {
                connected++;
                int mask = 0xFF; // Bits 0=UP, 1=DOWN, 2=LEFT, 3=RIGHT, 4=TrigA, 5=TrigB
                ushort btn = st.Gamepad.wButtons;
                if ((btn & 0x0001) != 0 || st.Gamepad.sThumbLY >  Deadzone) mask &= ~0x01; // UP
                if ((btn & 0x0002) != 0 || st.Gamepad.sThumbLY < -Deadzone) mask &= ~0x02; // DOWN
                if ((btn & 0x0004) != 0 || st.Gamepad.sThumbLX < -Deadzone) mask &= ~0x04; // LEFT
                if ((btn & 0x0008) != 0 || st.Gamepad.sThumbLX >  Deadzone) mask &= ~0x08; // RIGHT
                if ((btn & 0x5000) != 0) mask &= ~0x10; // Botó A (0x1000) o X (0x4000) -> Trigger A
                if ((btn & 0xA000) != 0) mask &= ~0x20; // Botó B (0x2000) o Y (0x8000) -> Trigger B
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

public class WaveOutPlayerV2 : IDisposable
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

    public WaveOutPlayerV2(int sampleRate)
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

public class Msx1CoreV2
{
    public const int SampleRate = 44100;
    private const double CpuClockHz = 3579545.0;
    private const double CyclesPerSample = CpuClockHz / SampleRate;

    // 4 eslots primaris x 8 blocs de 8 KB (Eslot 0=BIOS, 1=Cartutx, 2=Lliure, 3=64KB RAM)
    private byte[][][] Slots8;
    private byte[][] ActiveRead8;
    public int PortA8;

    // Mappers de cartutx (0=Plain, 1=Konami, 2=KonamiSCC, 3=ASCII8, 4=ASCII16)
    public int CartMapper = 0;
    private byte[][] CartBanks;
    private int CartBankCount = 0;
    public int[] MapperBanks = new int[4];

    // Xip de so Konami SCC (K051649 - 5 canals wavetable)
    private bool SccActive = false;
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

    private static readonly int[] Palette = new int[] {
        0x000000, 0x000000, 0x21C842, 0x5EDC78,
        0x5455ED, 0x7D76FC, 0xD4524D, 0x42EBF5,
        0xFC5554, 0xFF7978, 0xD4C154, 0xE6CE80,
        0x21B03B, 0xC95BBA, 0xCCCCCC, 0xFFFFFF
    };

    // Registres Z80A
    public int A, F, B, C, D, E, H, L;
    private int A2, F2, B2, C2, D2, E2, H2, L2;
    public int IX, IY, SP, PC, I, R;
    public bool IFF1, IFF2, Halted;
    private bool EiDelay;
    public long TotalCycles;
    private int Cycles;

    private static readonly byte[] SZP = new byte[256];

    static Msx1CoreV2()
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

    public Msx1CoreV2()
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
        else if (CartMapper == 1 || CartMapper == 2) // Konami / Konami SCC
        {
            MapperBanks[0] = 0;
            MapperBanks[1] = 1 % CartBankCount;
            MapperBanks[2] = 2 % CartBankCount;
            MapperBanks[3] = 3 % CartBankCount;
        }
        else if (CartMapper == 3) // ASCII8
        {
            MapperBanks[0] = MapperBanks[1] = MapperBanks[2] = MapperBanks[3] = 0;
        }
        else if (CartMapper == 4) // ASCII16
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
    }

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

        if (mapperType == 0) // Plain ROM (8 KB, 16 KB, 32 KB, 48 KB o 64 KB)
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
        else // MegaROM amb Mapper (1=Konami, 2=KonamiSCC, 3=ASCII8, 4=ASCII16)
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
        if (off < 0x80)
        {
            SccWave[off] = (byte)val;
        }
        else if (off < 0x8A)
        {
            int ch = (off - 0x80) >> 1;
            if ((off & 1) == 0) SccFreq[ch] = (SccFreq[ch] & 0x0F00) | val;
            else                SccFreq[ch] = (SccFreq[ch] & 0x00FF) | ((val & 0x0F) << 8);
        }
        else if (off < 0x8F)
        {
            SccVol[off - 0x8A] = val & 0x0F;
        }
        else if (off == 0x8F)
        {
            SccEnable = val & 0x1F;
        }
    }

    private void WriteCartMapper(int addr, int val)
    {
        if (CartBankCount <= 0) return;
        bool changed = false;

        switch (CartMapper)
        {
            case 1: // Konami (sense SCC): 0x6000, 0x8000, 0xA000 (banc 0 fix)
                if (addr >= 0x6000 && addr <= 0x7FFF) { MapperBanks[1] = val % CartBankCount; changed = true; }
                else if (addr >= 0x8000 && addr <= 0x9FFF) { MapperBanks[2] = val % CartBankCount; changed = true; }
                else if (addr >= 0xA000 && addr <= 0xBFFF) { MapperBanks[3] = val % CartBankCount; changed = true; }
                break;

            case 2: // Konami SCC: 0x5000, 0x7000, 0x9000, 0xB000 + registres SCC a 0x9800..0x9FFF
                if (addr >= 0x5000 && addr <= 0x57FF) { MapperBanks[0] = val % CartBankCount; changed = true; }
                else if (addr >= 0x7000 && addr <= 0x77FF) { MapperBanks[1] = val % CartBankCount; changed = true; }
                else if (addr >= 0x9000 && addr <= 0x97FF)
                {
                    MapperBanks[2] = val % CartBankCount;
                    SccActive = ((val & 0x3F) == 0x3F);
                    changed = true;
                }
                else if (addr >= 0x9800 && addr <= 0x9FFF && SccActive)
                {
                    WriteScc(addr, val);
                }
                else if (addr >= 0xB000 && addr <= 0xB7FF) { MapperBanks[3] = val % CartBankCount; changed = true; }
                break;

            case 3: // ASCII8: 0x6000, 0x6800, 0x7000, 0x7800
                if (addr >= 0x6000 && addr <= 0x67FF) { MapperBanks[0] = val % CartBankCount; changed = true; }
                else if (addr >= 0x6800 && addr <= 0x6FFF) { MapperBanks[1] = val % CartBankCount; changed = true; }
                else if (addr >= 0x7000 && addr <= 0x77FF) { MapperBanks[2] = val % CartBankCount; changed = true; }
                else if (addr >= 0x7800 && addr <= 0x7FFF) { MapperBanks[3] = val % CartBankCount; changed = true; }
                break;

            case 4: // ASCII16: 0x6000 (16KB a 0x4000) i 0x7000 (16KB a 0x8000)
                if (addr >= 0x6000 && addr <= 0x67FF)
                {
                    int b = (val * 2) % CartBankCount;
                    MapperBanks[0] = b;
                    MapperBanks[1] = (b + 1) % CartBankCount;
                    changed = true;
                }
                else if (addr >= 0x7000 && addr <= 0x77FF)
                {
                    int b = (val * 2) % CartBankCount;
                    MapperBanks[2] = b;
                    MapperBanks[3] = (b + 1) % CartBankCount;
                    changed = true;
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
        if (slot == 3)
        {
            Slots8[3][addr >> 13][addr & 0x1FFF] = (byte)(val & 0xFF);
        }
        else if (slot == 1 && CartMapper != 0)
        {
            WriteCartMapper(addr, val & 0xFF);
        }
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

        // Clic de teclat MSX1 (PPI 8255 port 0xAA bit 7)
        if ((PortAA & 0x80) != 0) mix += 3200;

        // Mescla dels 5 canals wavetable Konami SCC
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

    // ==================== VDP TMS9918A (SCANLINES + SPRITES) ====================
    private void RenderScanline(int y)
    {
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
        }
    }

    public void RunFrame()
    {
        AudioSamples = 0;

        for (int scanline = 0; scanline < 262; scanline++)
        {
            int target = Cycles + 228;
            while (Cycles < target)
            {
                bool allowIrq = !EiDelay;
                EiDelay = false;
                if (allowIrq && IFF1 && (VdpStatus & 0x80) != 0 && (VdpRegs[1] & 0x20) != 0)
                {
                    if (Halted) { Halted = false; PC = (PC + 1) & 0xFFFF; }
                    IFF1 = IFF2 = false;
                    Push16(PC);
                    PC = 0x0038;
                    Cycles += 13;
                    StepAudio(13);
                    continue;
                }
                int prev = Cycles;
                ExecOp(Fetch8());
                StepAudio(Cycles - prev);
            }

            if (scanline < 192) RenderScanline(scanline);
            else if (scanline == 192) VdpStatus |= 0x80;
        }
        TotalCycles += Cycles;
        Cycles = 0;
    }
}
'@

if (-not ("Msx1CoreV2" -as [type])) {
    Add-Type -TypeDefinition $csCode -Language CSharp
}

# ============================================================================
# 2. GESTIÓ DE BIOS, DETECCIÓ DE MAPPERS, ÀUDIO I TECLAT EN POWERSHELL
# ============================================================================
$script:Emu          = New-Object Msx1CoreV2
$script:Audio        = New-Object WaveOutPlayerV2([Msx1CoreV2]::SampleRate)
$script:Paused       = $false
$script:BiosLoaded   = "Cap"
$script:RomLoaded    = "Cap"
$script:RomBytes     = $null
$script:ForcedMapper = -1   # -1 = Auto, 0=Plain, 1=Konami, 2=KonamiSCC, 3=ASCII8, 4=ASCII16
$script:ActiveMapper = 0
$script:MapperNames  = @{ 0 = "Plain"; 1 = "Konami"; 2 = "Konami SCC"; 3 = "ASCII8"; 4 = "ASCII16" }
$scriptDir           = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

if (-not $script:Audio.IsOpen) {
    Write-Warning ("No s'ha pogut obrir winmm.dll (codi {0}). Continuant sense so." -f $script:Audio.LastError)
}

function Test-Msx1BiosFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 16384 -or $bytes.Length -gt 65536) { return $false }
    return ($bytes[0x0041] -eq 0xC3 -and $bytes[0x0044] -eq 0xC3 -and $bytes[0x0047] -eq 0xC3)
}

# Heurística de detecció de mapper MSX1 escrita en PowerShell pur
function Detect-MsxMapper([byte[]]$Bytes) {
    if ($null -eq $Bytes -or $Bytes.Length -le 32768) { return 0 }

    $hitsScc = 0; $hitsKonami = 0; $hitsAscii8 = 0; $hitsAscii16 = 0
    $hits6000 = 0; $hits7000 = 0
    $pos = 0
    $limit = $Bytes.Length - 3

    while ($pos -lt $limit) {
        $idx = [Array]::IndexOf($Bytes, [byte]0x32, $pos) # LD (nnnn), A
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
        return 4 # ASCII16
    }

    $scores = @{
        1 = ($hitsKonami * 4) + $hits6000
        2 = ($hitsScc * 4) + $hits7000
        3 = ($hitsAscii8 * 4) + $hits6000 + $hits7000
        4 = ($hitsAscii16 * 4) + $hits6000 + $hits7000
    }

    $bestType = 0
    $bestScore = 0
    foreach ($k in @(2, 1, 3, 4)) {
        if ($scores[$k] -gt $bestScore) {
            $bestScore = $scores[$k]
            $bestType = $k
        }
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

# Mapa de teclat MSX1 (PPI 8255)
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
# 3. INTERFÍCIE WINFORMS, MENÚ DE MAPPERS I BUCLE PRINCIPAL 60 FPS + XINPUT
# ============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "MSX1 PowerShell Emulator"
$form.ClientSize = New-Object System.Drawing.Size(512, 408)
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.KeyPreview = $true
$form.AllowDrop = $true

$menu = New-Object System.Windows.Forms.MenuStrip

$mFile = New-Object System.Windows.Forms.ToolStripMenuItem("Fitxer")
$miBios = New-Object System.Windows.Forms.ToolStripMenuItem("Carregar BIOS...")
$miCart = New-Object System.Windows.Forms.ToolStripMenuItem("Carregar Cartutx ROM...")
$miEject = New-Object System.Windows.Forms.ToolStripMenuItem("Expulsar Cartutx")
$miExit = New-Object System.Windows.Forms.ToolStripMenuItem("Sortir")
[void]$mFile.DropDownItems.AddRange(@($miBios, $miCart, $miEject, $miExit))

$mMach = New-Object System.Windows.Forms.ToolStripMenuItem("Màquina")
$miReset = New-Object System.Windows.Forms.ToolStripMenuItem("Reset")
$miPause = New-Object System.Windows.Forms.ToolStripMenuItem("Pausa / Continua")
$mi2x = New-Object System.Windows.Forms.ToolStripMenuItem("Escala 2x (512x384)")
$mi3x = New-Object System.Windows.Forms.ToolStripMenuItem("Escala 3x (768x576)")
$miDump = New-Object System.Windows.Forms.ToolStripMenuItem("Bolcar estat CPU/Mapper/Joy a consola")
[void]$mMach.DropDownItems.AddRange(@($miReset, $miPause, $mi2x, $mi3x, $miDump))

$mMapper = New-Object System.Windows.Forms.ToolStripMenuItem("Mapper")
$miMapAuto = New-Object System.Windows.Forms.ToolStripMenuItem("Automàtic (Recomanat)")
$miMapAuto.Checked = $true
$miMapPlain = New-Object System.Windows.Forms.ToolStripMenuItem("Plain (sense mapper)")
$miMapKonami = New-Object System.Windows.Forms.ToolStripMenuItem("Konami (8 KB)")
$miMapScc = New-Object System.Windows.Forms.ToolStripMenuItem("Konami SCC (8 KB + Àudio SCC)")
$miMapAscii8 = New-Object System.Windows.Forms.ToolStripMenuItem("ASCII8 (8 KB)")
$miMapAscii16 = New-Object System.Windows.Forms.ToolStripMenuItem("ASCII16 (16 KB)")
$mapperMenuItems = @($miMapAuto, $miMapPlain, $miMapKonami, $miMapScc, $miMapAscii8, $miMapAscii16)
[void]$mMapper.DropDownItems.AddRange($mapperMenuItems)

$mAudio = New-Object System.Windows.Forms.ToolStripMenuItem("Àudio")
$miMute = New-Object System.Windows.Forms.ToolStripMenuItem("Silenciar (Mute)")
$miMute.CheckOnClick = $true
$miVol25 = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 25%")
$miVol50 = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 50%")
$miVol75 = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 75% (Per defecte)")
$miVol100 = New-Object System.Windows.Forms.ToolStripMenuItem("Volum 100%")
[void]$mAudio.DropDownItems.AddRange(@($miMute, $miVol25, $miVol50, $miVol75, $miVol100))

[void]$menu.Items.AddRange(@($mFile, $mMach, $mMapper, $mAudio))
$form.MainMenuStrip = $menu
$form.Controls.Add($menu)

$pictureBox = New-Object System.Windows.Forms.PictureBox
$pictureBox.Location = New-Object System.Drawing.Point(0, $menu.Height)
$pictureBox.Size = New-Object System.Drawing.Size(512, 384)
$form.Controls.Add($pictureBox)

$bitmap = New-Object System.Drawing.Bitmap(256, 192, [System.Drawing.Imaging.PixelFormat]::Format32bppRgb)
$rect = New-Object System.Drawing.Rectangle(0, 0, 256, 192)

$pictureBox.Add_Paint({
    param($s, $e)
    $e.Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
    $e.Graphics.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $e.Graphics.DrawImage($bitmap, $pictureBox.ClientRectangle)
})

function Set-MapperSelection([int]$Mode, [System.Windows.Forms.ToolStripMenuItem]$SelectedItem) {
    foreach ($it in $mapperMenuItems) { $it.Checked = ($it -eq $SelectedItem) }
    $script:ForcedMapper = $Mode
    if ($null -ne $script:RomBytes) { Apply-LoadedCartridge }
}

# Events de menú
$miBios.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "MSX1 BIOS (*.rom)|*.rom|Tots els fitxers (*.*)|*.*"
    $ofd.InitialDirectory = $scriptDir
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [void](Load-BiosFromFile $ofd.FileName) }
})
$miCart.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "Cartutx MSX1 (*.rom)|*.rom|Tots els fitxers (*.*)|*.*"
    $ofd.InitialDirectory = $scriptDir
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Load-CartridgeFromFile $ofd.FileName }
})
$miEject.Add_Click({
    $script:Audio.ResetQueue()
    $script:Emu.ClearCartridge()
    $script:Emu.Reset()
    $script:RomBytes = $null
    $script:RomLoaded = "Cap"
    $script:ActiveMapper = 0
})
$miExit.Add_Click({ $form.Close() })
$miReset.Add_Click({ $script:Audio.ResetQueue(); $script:Emu.Reset() })
$miPause.Add_Click({ $script:Paused = -not $script:Paused; if ($script:Paused) { $script:Audio.ResetQueue() } })
$mi2x.Add_Click({ $pictureBox.Size = New-Object System.Drawing.Size(512, 384); $form.ClientSize = New-Object System.Drawing.Size(512, (384 + $menu.Height)) })
$mi3x.Add_Click({ $pictureBox.Size = New-Object System.Drawing.Size(768, 576); $form.ClientSize = New-Object System.Drawing.Size(768, (576 + $menu.Height)) })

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

$miDump.Add_Click({
    $b = $script:Emu.MapperBanks
    Write-Host ("PC=0x{0:X4} A8=0x{1:X2} | Mapper={2} Bancs=[{3},{4},{5},{6}] | Joy1=0x{7:X2} Joy2=0x{8:X2}" -f `
        $script:Emu.PC, $script:Emu.PortA8, $script:MapperNames[$script:ActiveMapper], $b[0], $b[1], $b[2], $b[3], `
        $script:Emu.JoyState[0], $script:Emu.JoyState[1]) -ForegroundColor Magenta
})

$form.Add_DragEnter({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy }
})
$form.Add_DragDrop({
    param($s, $e)
    $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    if ($files.Length -gt 0) {
        if (Test-Msx1BiosFile $files[0]) { [void](Load-BiosFromFile $files[0]) }
        else { Load-CartridgeFromFile $files[0] }
    }
})

$form.Add_KeyDown({
    param($s, $e)
    $entry = $script:KeyMap[$e.KeyCode]
    if ($null -ne $entry) {
        $script:Emu.KeyMatrix[$entry[0]] = [byte]($script:Emu.KeyMatrix[$entry[0]] -band (-bnot $entry[1]) -band 0xFF)
    }
    $e.SuppressKeyPress = $true
})
$form.Add_KeyUp({
    param($s, $e)
    $entry = $script:KeyMap[$e.KeyCode]
    if ($null -ne $entry) {
        $script:Emu.KeyMatrix[$entry[0]] = [byte]($script:Emu.KeyMatrix[$entry[0]] -bor $entry[1])
    }
})

$form.Show()

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$fpsTimer = [System.Diagnostics.Stopwatch]::StartNew()
$framesInSec = 0
$padCount = 0

try {
    while ($form.Visible) {
        $frameStart = $sw.Elapsed.TotalMilliseconds

        # Sondeig de comandaments XInput (Ports 1 i 2 -> PSG Reg 14/15)
        $padCount = [XInputBridgeV2]::Poll($script:Emu.JoyState)

        if (-not $script:Paused) {
            $script:Emu.RunFrame()
            if ($script:Audio.IsOpen -and $script:Emu.AudioSamples -gt 0) {
                $script:Audio.Submit($script:Emu.AudioBuffer, $script:Emu.AudioSamples)
            }
        }

        $bmpData = $bitmap.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, $bitmap.PixelFormat)
        [System.Runtime.InteropServices.Marshal]::Copy($script:Emu.FrameBuffer, 0, $bmpData.Scan0, $script:Emu.FrameBuffer.Length)
        $bitmap.UnlockBits($bmpData)

        $pictureBox.Invalidate()
        [System.Windows.Forms.Application]::DoEvents()

        $framesInSec++
        if ($fpsTimer.ElapsedMilliseconds -ge 500) {
            $fps = [Math]::Round($framesInSec / ($fpsTimer.ElapsedMilliseconds / 1000.0), 1)
            $mapInfo = if ($null -ne $script:RomBytes) { $script:MapperNames[$script:ActiveMapper] } else { "BASIC" }
            $padInfo = if ($padCount -gt 0) { " | PAD:$padCount" } else { "" }
            $form.Text = "MSX1 PS | {0} FPS | {1}{2} | {3}" -f $fps, $mapInfo, $padInfo, $script:RomLoaded
            $framesInSec = 0
            $fpsTimer.Restart()
        }

        $queued = $script:Audio.GetQueuedCount()
        $elapsed = $sw.Elapsed.TotalMilliseconds - $frameStart
        if ($queued -ge 4 -and $elapsed -lt 16.0) {
            [System.Threading.Thread]::Sleep([int](16.0 - $elapsed))
        } elseif ($elapsed -lt 15.0 -and -not $script:Audio.IsOpen) {
            [System.Threading.Thread]::Sleep([int](15.0 - $elapsed))
        }
    }
} finally {
    $script:Audio.Dispose()
    $bitmap.Dispose()
}
