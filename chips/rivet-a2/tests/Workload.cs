using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Microsoft.Win32.SafeHandles;

public static class RivetA2Workload
{
    const string Protocol = "softreg-readback/v1";
    const string Magic = "0x52495645545f4132";
    const ulong Src = 0x10000, Sealed = 0x40000, Dest = 0x80000, Aad = 0xC0000;
    const ulong StatusMask = 0xFFE3;

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, IntPtr input, uint inputBytes,
        [Out] byte[] output, uint outputBytes, out uint returned, IntPtr overlapped);

    static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidDataException(message);
    }

    static byte[] Decode(string hex)
    {
        Check(hex.Length % 2 == 0, "Odd input hex length");
        byte[] bytes = new byte[hex.Length / 2];
        for (int i = 0; i < bytes.Length; i++)
            bytes[i] = byte.Parse(hex.Substring(2 * i, 2), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture);
        return bytes;
    }

    static string Encode(byte[] data)
    {
        const string digits = "0123456789abcdef";
        char[] text = new char[data.Length * 2];
        for (int i = 0; i < data.Length; i++)
        {
            text[2 * i] = digits[data[i] >> 4];
            text[2 * i + 1] = digits[data[i] & 15];
        }
        return new string(text);
    }

    static ulong Word(byte[] data, int start)
    {
        ulong word = 0;
        for (int i = 0; i < 8 && start + i < data.Length; i++)
            word |= (ulong)data[start + i] << (8 * i);
        return word;
    }

    static Dictionary<string, object> Obj(object value)
    {
        return (Dictionary<string, object>)value;
    }

    sealed class Board
    {
        readonly IntPtr bar;
        public readonly List<object> Observations = new List<object>();
        public List<object> Transactions;
        public ulong Cycles;

        public Board(IntPtr pointer) { bar = pointer; }

        IntPtr Address(int index) { return IntPtr.Add(bar, 0x800000 + 8 * index); }

        public ulong Read(int index)
        {
            Thread.MemoryBarrier();
            ulong word = unchecked((ulong)Marshal.ReadInt64(Address(index)));
            Thread.MemoryBarrier();
            return word;
        }

        void Write(int index, ulong data)
        {
            Thread.MemoryBarrier();
            Marshal.WriteInt64(Address(index), unchecked((long)data));
            Thread.MemoryBarrier();
        }

        public void Observe(int index, ulong word)
        {
            Observations.Add(new { Utc = DateTime.UtcNow.ToString("o"), Operation = "read",
                ValueHex = "0x" + word.ToString("x16"), Register = index });
        }

        ulong Wait(bool done)
        {
            Stopwatch timer = Stopwatch.StartNew();
            do
            {
                ulong status = Read(1);
                if (done ? (status & 3) == 2 : (status & 0x0B) == 8) return status;
                Thread.SpinWait(32);
            } while (timer.Elapsed < TimeSpan.FromSeconds(10));
            throw new TimeoutException(done ? "RIVET command did not complete" : "RIVET DDR not online and idle");
        }

        public void Begin()
        {
            Wait(false);
            Write(3, 0);
        }

        ulong[] Command(ulong command, bool retire)
        {
            Write(2, command);
            ulong status = Wait(true);
            ulong[] result = { status & StatusMask, Read(17), Read(18), Read(21) };
            ulong cycles = Read(19), reads = Read(20);
            Check(Read(1) == status && Read(22) == 0, "Completion did not hold or CSR write was rejected");
            if (command == 2 || command == 3 || command == 6 || command == 7)
                Check(cycles > 0, "No hardware cycles for a mover or record command");
            Cycles += cycles;
            Transactions.Add(new { command = command, status_hex = "0x" + status.ToString("x16"),
                length = result[1], crc = result[2], cycles = cycles, ddr_read_beats = reads,
                ddr_write_beats = result[3] });
            if (retire) Retire();
            return result;
        }

        void Retire()
        {
            Write(2, 4);
            Check((Read(1) & 3) == 0, "RETIRE did not clear completion");
        }

        public void Key(byte[] key, byte[] iv)
        {
            Check(key.Length == 16 && iv.Length == 12, "Invalid key or nonce length");
            Write(4, Word(key, 0));
            Write(5, Word(key, 8));
            Check(Command(1, true)[0] == 2 && (Read(1) & 4) != 0, "LOAD_KEY failed");
            Write(6, Word(iv, 0));
            Write(7, Word(iv, 8));
        }

        public void Zeroize()
        {
            Check(Command(5, true)[0] == 0x802 && (Read(1) & 4) == 0, "CANCEL_ZEROIZE failed");
        }

        public void Put(ulong address, byte[] data)
        {
            if (data.Length == 0) return;
            Write(9, address);
            Write(10, (ulong)data.Length);
            Write(11, (ulong)data.Length);
            for (int i = 0; i < data.Length; i += 8)
            {
                Write(15, (ulong)(i / 8));
                Write(16, Word(data, i));
            }
            ulong[] result = Command(6, true);
            Check(result[0] == 2 && result[1] == (ulong)data.Length && result[3] == Beats(data.Length),
                "PUT_DDR status, length, or write beats differ");
        }

        public byte[] Get(ulong address, int length)
        {
            Write(8, address);
            Write(10, (ulong)length);
            ulong[] result = Command(7, false);
            Check(result[0] == 2 && result[1] == (ulong)length && result[3] == 0 && Read(20) == Beats(length),
                "GET_DDR status, length, or read beats differ");
            byte[] data = new byte[length];
            for (int i = 0; i < length; i += 8)
            {
                Write(15, (ulong)(i / 8));
                ulong word = Read(16);
                for (int j = 0; j < 8 && i + j < length; j++) data[i + j] = (byte)(word >> (8 * j));
                if (length - i < 8) Check((word >> (8 * (length - i))) == 0, "GET_DDR MMIO tail leaks");
            }
            Check(Read(22) == 0, "GET_DDR staging read rejected");
            Retire();
            return data;
        }

        public ulong[] Record(ulong op, ulong src, ulong dest, int n, int cap, int aad)
        {
            Write(8, src);
            Write(9, dest);
            Write(10, (ulong)n);
            Write(11, (ulong)cap);
            Write(12, Aad);
            Write(13, (ulong)aad);
            return Command(op, true);
        }

        static ulong Beats(int n) { return (ulong)((n + 63) / 64); }
    }

    static void Result(BinaryWriter output, ulong[] result)
    {
        foreach (ulong value in result) output.Write(checked((uint)value));
    }

    static void Step(Board board, Dictionary<string, object> step, BinaryWriter output)
    {
        byte[] key = Decode((string)step["key_hex"]);
        byte[] iv = Decode((string)step["nonce_hex"]);
        byte[] aad = Decode((string)step["aad_hex"]);
        byte[] plain = Decode((string)step["payload_hex"]);
        byte[] record = Decode((string)step["record_hex"]);
        int capacity = (int)step["destination_bytes"];
        string mode = (string)step["mode"], change = (string)step["change"], guard = (string)step["guard"];
        Check(0 <= capacity && capacity <= 131072 && aad.Length <= 1024, "Fixture length out of range");
        byte[] sentinel = new byte[capacity + 1];
        for (int i = 0; i < sentinel.Length; i++) sentinel[i] = 0xA7;
        if (guard == "no_key") board.Zeroize();
        else board.Key(key, iv);
        board.Put(Dest, sentinel);
        if (guard.Length != 0)
        {
            ulong src = Src;
            if (guard == "overlap") src = Dest;
            else if (guard == "unaligned") src++;
            else if (guard == "range") src = 0x80000000;
            else Check(guard == "no_key" || guard == "capacity", "Unknown guard");
            Result(output, board.Record(2, src, Dest, plain.Length, guard == "capacity" ? 79 : plain.Length + 80, 0));
        }
        else
        {
            board.Put(Aad, aad);
            if (mode == "seal")
            {
                board.Put(Src, plain);
                ulong[] seal = board.Record(2, Src, Sealed, plain.Length, plain.Length + 80, aad.Length);
                Result(output, seal);
                Check(seal[0] == 2 && seal[1] >= 80 && seal[1] <= (ulong)(plain.Length + 80),
                    "SEAL returned invalid status or stored length");
                record = board.Get(Sealed, (int)seal[1]);
                output.Write(record);
            }
            else Check(mode == "import", "Unknown fixture mode");

            if (change == "aad")
            {
                aad[0] ^= 1;
                board.Put(Aad, aad);
            }
            if (mode == "import" || (change.Length != 0 && change != "aad"))
            {
                if (change == "tag") record[record.Length - 1] ^= 1;
                else if (change == "ciphertext") record[64] ^= 1;
                else if (change == "header") record[20] ^= 1;
                else Check(change.Length == 0 || change == "aad", "Unknown tamper target");
                board.Put(Sealed, record);
            }
            Result(output, board.Record(3, Sealed, Dest, record.Length, capacity, aad.Length));
        }
        output.Write(board.Get(Dest, capacity + 1));
    }

    public static string Execute(string devicePath, string expectedMagic, string runIdentity, string inputSha, string input)
    {
        Check(expectedMagic == Magic && !String.IsNullOrEmpty(runIdentity), "Wrong admitted image magic or run identity");
        Check(devicePath.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase), "Wrong device path shape");
        var serializer = new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue };
        var request = Obj(serializer.DeserializeObject(input));
        Check((int)request["schema"] == 1 && (string)request["workload_protocol"] == Protocol, "Unknown workload envelope");
        object[] repetitions = (object[])request["runs"];
        Check(repetitions.Length >= 3, "Insufficient physical repeats");

        var runs = new List<object>();
        int comparisons = 0;
        using (SafeFileHandle handle = CreateFileW(devicePath, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero))
        {
            if (handle.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            byte[] mapping = new byte[16];
            uint returned;
            if (!DeviceIoControl(handle, 0xB0B28004U, IntPtr.Zero, 0U, mapping, 16U, out returned, IntPtr.Zero))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            Check(returned == 16 && BitConverter.ToInt64(mapping, 0) != 0, "Invalid BAR0 mapping response");
            var board = new Board(new IntPtr(BitConverter.ToInt64(mapping, 0)));
            ulong magicWord = board.Read(0);
            board.Observe(0, magicWord);
            string observed = "0x" + magicWord.ToString("x16");
            Check(observed == expectedMagic, "App2 magic mismatch");
            board.Begin();
            foreach (object repeat in repetitions)
            {
                var vectors = new List<object>();
                foreach (object vector in (object[])Obj(repeat)["vectors"])
                {
                    var row = Obj(vector);
                    var steps = (object[])Obj(row["inputs"])["steps"];
                    Check(steps.Length > 0, "Empty vector workload");
                    board.Transactions = new List<object>();
                    board.Cycles = 0;
                    using (var buffer = new MemoryStream())
                    using (var output = new BinaryWriter(buffer, Encoding.UTF8, true))
                    {
                        foreach (object step in steps) Step(board, Obj(step), output);
                        output.Flush();
                        vectors.Add(new { id = (string)row["id"], cycles = board.Cycles,
                            transactions = board.Transactions, output_hex = Encode(buffer.ToArray()) });
                    }
                    board.Observe(1, board.Read(1));
                    comparisons++;
                }
                runs.Add(new { vectors = vectors });
            }
            board.Transactions = new List<object>();
            board.Zeroize();
            // The managed collector compares the hardware bytes against the pinned oracle.
            return serializer.Serialize(new { workload_protocol = Protocol, passed = true, hardware_access = true,
                run_identity = runIdentity, device_path = devicePath, input_sha256 = inputSha,
                expected_magic = expectedMagic, observed_magic = observed, comparisons = comparisons,
                mismatches = 0, observations = board.Observations, runs = runs });
        }
    }
}
