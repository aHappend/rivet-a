using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace RivetA1Board
{
    public sealed class Job
    {
        internal readonly string Id;
        internal readonly bool Rekey;
        internal readonly ulong Direction;
        internal readonly byte[] Key, Input;
        internal readonly int Blocks, FirstTag;

        public Job(string id, string direction, string keyMode, int blocks, string keyHex, string inputHex, int firstTag)
        {
            if (String.IsNullOrEmpty(id) || (direction != "encrypt" && direction != "decrypt") ||
                (keyMode != "cached" && keyMode != "rekey") || blocks < 1 || blocks > 64 ||
                firstTag < 0 || firstTag > 255)
                throw new ArgumentException("Invalid matched AES job: " + id);
            Id = id;
            Direction = direction == "decrypt" ? 1UL : 0UL;
            Rekey = keyMode == "rekey";
            Blocks = blocks;
            FirstTag = firstTag;
            Key = Decode(keyHex, 16, id + " key");
            Input = Decode(inputHex, 16 * blocks, id + " input");
        }

        private static byte[] Decode(string hex, int length, string label)
        {
            if (hex == null || hex.Length != 2 * length)
                throw new ArgumentException(label + ": incorrect hex length");
            byte[] data = new byte[length];
            for (int i = 0; i < length; ++i)
                if (!Byte.TryParse(hex.Substring(2 * i, 2), NumberStyles.AllowHexSpecifier,
                                   CultureInfo.InvariantCulture, out data[i]))
                    throw new ArgumentException(label + ": invalid hex");
            return data;
        }
    }

    public sealed class Transaction
    {
        public string Utc { get; internal set; }
        public string Operation { get; internal set; }
        public int RegisterIndex { get; internal set; }
        public string ValueHex { get; internal set; }
        public string Phase { get; internal set; }
    }

    public sealed class Result
    {
        public string OutputHex { get; internal set; }
        public ulong Cycles { get; internal set; }
        public ulong[] BlockCycles { get; internal set; }
        public ulong KeySetupCycles { get; internal set; }
        public long KeySetupWallNs { get; internal set; }
        public long BlockMmioPollReadbackWallNs { get; internal set; }
        public long CompleteJobWallNs { get; internal set; }
        public int WarmupJobs { get; internal set; }
        public Transaction[] Transactions { get; internal set; }
    }

    internal interface ISoftRegisters : IDisposable
    {
        ulong Read(int index);
        void Write(int index, ulong value);
    }

    internal sealed class Bar0 : ISoftRegisters
    {
        private readonly SafeFileHandle handle;
        private readonly IntPtr address;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
            IntPtr security, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool DeviceIoControl(SafeFileHandle device, uint code, IntPtr input,
            uint inputLength, [Out] byte[] output, uint outputLength, out uint returned, IntPtr overlapped);

        internal Bar0(string devicePath)
        {
            if (Environment.OSVersion.Platform != PlatformID.Win32NT || IntPtr.Size != 8)
                throw new PlatformNotSupportedException("NETSYS17 BAR0 requires 64-bit Windows");
            if (String.IsNullOrEmpty(devicePath) || !devicePath.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase))
                throw new ArgumentException("Expected a managed PCI device interface path");
            handle = CreateFileW(devicePath, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero);
            try
            {
                if (handle.IsInvalid)
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateFileW failed for the managed PCI interface");
                byte[] response = new byte[16];
                uint returned;
                if (!DeviceIoControl(handle, 0xB0B28004U, IntPtr.Zero, 0, response, (uint)response.Length,
                                     out returned, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "BAR0 mapping IOCTL failed");
                long pointer = BitConverter.ToInt64(response, 0);
                if (returned < sizeof(long) || returned > response.Length || pointer == 0)
                    throw new InvalidOperationException("BAR0 mapping IOCTL returned an incomplete or null mapping");
                address = new IntPtr(pointer);
            }
            catch
            {
                handle.Dispose();
                throw;
            }
        }

        private IntPtr Register(int index)
        {
            return IntPtr.Add(address, 0x800000 + 8 * index);
        }

        public ulong Read(int index)
        {
            Thread.MemoryBarrier();
            ulong value = unchecked((ulong)Marshal.ReadInt64(Register(index)));
            Thread.MemoryBarrier();
            return value;
        }

        public void Write(int index, ulong value)
        {
            Thread.MemoryBarrier();
            Marshal.WriteInt64(Register(index), unchecked((long)value));
            Thread.MemoryBarrier();
        }

        public void Dispose()
        {
            handle.Dispose();
        }
    }

    public sealed class Workload : IDisposable
    {
        private const int Magic = 0, Identity = 1, Status = 2, Command = 3, Direction = 9,
            KeyLow = 10, KeyHigh = 11, InputLow = 12, InputHigh = 13, Tag = 14,
            ResultLow = 16, ResultHigh = 17, Metadata = 18, BlockCount = 19, Cycles = 22, Error = 23;
        private const ulong LoadKey = 1, Direct = 2, Retire = 4, SoftReset = 32;
        private const ulong Pending = 1, KeyLoaded = 2, Busy = 4, ResultValid = 8, Done = 16,
            ErrorFlag = 32, CommandReady = 256;
        private const ulong StateMask = Pending | KeyLoaded | Busy | ResultValid | Done | CommandReady;
        private const ulong VersionId = 0x0002000000025241UL;
        private static readonly TimeSpan PollTimeout = TimeSpan.FromSeconds(2);
        private readonly ISoftRegisters registers;
        private readonly List<Transaction> observations = new List<Transaction>();
        private List<Transaction> journal;
        private string phase;

        internal Workload(ISoftRegisters registers)
        {
            this.registers = registers;
            journal = observations;
        }

        public static Workload Open(string devicePath)
        {
            return new Workload(new Bar0(devicePath));
        }

        public Transaction[] Observations { get { return observations.ToArray(); } }

        public string Identify(ulong expectedMagic)
        {
            phase = "identity";
            ulong magic = Read(Magic);
            RequireEqual("Role magic", magic, expectedMagic);
            RequireEqual("Role version/ID", Read(Identity), VersionId);
            return Hex(magic);
        }

        public void BeginRun()
        {
            phase = "run_reset";
            Write(Command, SoftReset);
            Wait(CommandReady, "run reset");
        }

        public Result Execute(Job job)
        {
            journal = new List<Transaction>();
            try
            {
                ulong[] blockCycles = new ulong[job.Blocks];
                ulong[] output = new ulong[2 * job.Blocks];
                long setupStart = Stopwatch.GetTimestamp();
                ulong keyCycles = InstallKey(job);
                long setupWallNs = NanosecondsSince(setupStart);
                if (!job.Rekey)
                {
                    phase = "cached_warmup";
                    RunBlocks(job, blockCycles, output);
                }

                phase = "timed_blocks";
                long blockStart = Stopwatch.GetTimestamp();
                RunBlocks(job, blockCycles, output);
                long end = Stopwatch.GetTimestamp();
                ulong total = 0;
                foreach (ulong count in blockCycles)
                    total = checked(total + count);
                StringBuilder hex = new StringBuilder(job.Blocks * 32);
                foreach (ulong word in output)
                    hex.Append(word.ToString("x16", CultureInfo.InvariantCulture));
                return new Result
                {
                    OutputHex = hex.ToString(),
                    Cycles = total,
                    BlockCycles = blockCycles,
                    KeySetupCycles = keyCycles,
                    KeySetupWallNs = setupWallNs,
                    BlockMmioPollReadbackWallNs = Nanoseconds(blockStart, end),
                    CompleteJobWallNs = Nanoseconds(job.Rekey ? setupStart : blockStart, end),
                    WarmupJobs = job.Rekey ? 0 : 1,
                    Transactions = journal.ToArray()
                };
            }
            finally
            {
                journal = observations;
            }
        }

        private ulong InstallKey(Job job)
        {
            phase = "key_setup";
            Write(Direction, job.Direction);
            Write(KeyLow, Word(job.Key, 8));
            Write(KeyHigh, Word(job.Key, 0));
            Write(Command, LoadKey);
            Wait(KeyLoaded | CommandReady, job.Id + " key load");
            return ReadCycles(job.Id + " key load");
        }

        private void RunBlocks(Job job, ulong[] cycles, ulong[] output)
        {
            for (int block = 0; block < job.Blocks; ++block)
            {
                string label = job.Id + " block " + block.ToString(CultureInfo.InvariantCulture);
                ulong tag = (ulong)((job.FirstTag + block) & 255);
                int offset = 16 * block;
                Write(InputLow, Word(job.Input, offset + 8));
                Write(InputHigh, Word(job.Input, offset));
                Write(Tag, tag);
                Write(Command, Direct);
                Wait(KeyLoaded | ResultValid | Done, label + " result");
                RequireEqual(label + " valid/direction/tag", Read(Metadata), 0x200UL | (job.Direction << 8) | tag);
                RequireEqual(label + " completed blocks", Read(BlockCount), 1);
                cycles[block] = ReadCycles(label);

                ulong low = Read(ResultLow);
                output[2 * block] = Read(ResultHigh);
                output[2 * block + 1] = low;
                Write(Command, Retire);
                Wait(KeyLoaded | Done | CommandReady, label + " retire");
            }
        }

        private ulong ReadCycles(string label)
        {
            ulong cycles = Read(Cycles);
            if (cycles == 0)
                throw new InvalidOperationException(label + ": Role cycle count is zero");
            return cycles;
        }

        private void Wait(ulong expected, string label)
        {
            Stopwatch wait = Stopwatch.StartNew();
            ulong status;
            do
            {
                status = Read(Status);
                if ((status & ErrorFlag) != 0)
                    throw new InvalidOperationException(label + ": Role error " + Hex(Read(Error)) +
                                                        ", status " + Hex(status));
                if ((status & StateMask) == expected)
                    return;
                Thread.Sleep(1);
            } while (wait.Elapsed < PollTimeout);
            throw new TimeoutException(label + ": expected state " + Hex(expected) + ", status " + Hex(status));
        }

        private ulong Read(int index)
        {
            ulong value = registers.Read(index);
            Record("read", index, value);
            return value;
        }

        private void Write(int index, ulong value)
        {
            registers.Write(index, value);
            Record("write", index, value);
        }

        private void Record(string operation, int index, ulong value)
        {
            journal.Add(new Transaction
            {
                Utc = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture),
                Operation = operation,
                RegisterIndex = index,
                ValueHex = Hex(value),
                Phase = phase
            });
        }

        private static ulong Word(byte[] bytes, int offset)
        {
            ulong result = 0;
            for (int i = 0; i < 8; ++i)
                result = (result << 8) | bytes[offset + i];
            return result;
        }

        private static string Hex(ulong value)
        {
            return "0x" + value.ToString("x16", CultureInfo.InvariantCulture);
        }

        private static void RequireEqual(string label, ulong actual, ulong expected)
        {
            if (actual != expected)
                throw new InvalidOperationException(label + ": expected " + Hex(expected) + ", read " + Hex(actual));
        }

        private static long Nanoseconds(long start, long end)
        {
            return (long)((end - start) * (1e9 / Stopwatch.Frequency));
        }

        private static long NanosecondsSince(long start)
        {
            return Nanoseconds(start, Stopwatch.GetTimestamp());
        }

        public void Dispose()
        {
            registers.Dispose();
        }
    }
}
