#include <cuda_runtime.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Byte = std::uint8_t;
using Word = std::uint32_t;
using Clock = std::chrono::steady_clock;
constexpr int warmups = 32, samples = 31, default_repeats = 128;
constexpr int max_bytes = 64 * 16;
constexpr double headroom = 2.0;

__host__ __device__ constexpr Word xtime(Word x) {
    return ((x & 0x7f7f7f7f) << 1) ^ (((x & 0x80808080) >> 7) * 0x1b);
}

constexpr Byte multiply(Byte x, Byte y) {
    Byte result = 0;
    for (; y; y >>= 1, x = xtime(x))
        if (y & 1) result ^= x;
    return result;
}

struct Tables { Byte forward[256], inverse[256]; };

constexpr Tables make_tables() {
    Tables tables{};
    for (int i = 0; i < 256; ++i) {
        Byte x = 1, base = i;
        for (int exp = 254; exp; exp >>= 1, base = multiply(base, base))
            if (exp & 1) x = multiply(x, base);
        const unsigned doubled = x | (unsigned(x) << 8);
        const Byte y = (doubled ^ (doubled >> 7) ^ (doubled >> 6)
                        ^ (doubled >> 5) ^ (doubled >> 4) ^ 0x63) & 0xff;
        tables.forward[i] = y;
        tables.inverse[y] = i;
    }
    return tables;
}

__constant__ Tables sbox = make_tables();

struct Schedule { uint4 round[11]; bool decrypt; };

template<int Bytes>
__device__ Word rotate(Word x) {
    return (x >> (8 * Bytes)) | (x << (32 - 8 * Bytes));
}

__device__ Word sub_column(Word a, Word b, Word c, Word d, const Byte* box) {
    return Word(box[a & 255]) | (Word(box[(b >> 8) & 255]) << 8)
         | (Word(box[(c >> 16) & 255]) << 16) | (Word(box[d >> 24]) << 24);
}

__global__ void install(Schedule* schedule, uint4 key, bool decrypt) {
    schedule->decrypt = decrypt;
    schedule->round[0] = key;
    for (int i = 1, rcon = 1; i <= 10; ++i, rcon = xtime(rcon)) {
        const Word t = rotate<1>(key.w);
        key.x ^= sub_column(t, t, t, t, sbox.forward) ^ rcon;
        key.y ^= key.x;
        key.z ^= key.y;
        key.w ^= key.z;
        schedule->round[i] = key;
    }
}

template<bool Decrypt>
__device__ uint4 sub_shift(uint4 a) {
    const Byte* box = Decrypt ? sbox.inverse : sbox.forward;
    if constexpr (Decrypt)
        return {sub_column(a.x, a.w, a.z, a.y, box), sub_column(a.y, a.x, a.w, a.z, box),
                sub_column(a.z, a.y, a.x, a.w, box), sub_column(a.w, a.z, a.y, a.x, box)};
    else
        return {sub_column(a.x, a.y, a.z, a.w, box), sub_column(a.y, a.z, a.w, a.x, box),
                sub_column(a.z, a.w, a.x, a.y, box), sub_column(a.w, a.x, a.y, a.z, box)};
}

template<bool Decrypt>
__device__ Word mix(Word x) {
    if constexpr (Decrypt) x ^= xtime(xtime(x ^ rotate<2>(x)));
    const Word t = x ^ rotate<2>(x);
    return x ^ t ^ rotate<1>(t) ^ xtime(x ^ rotate<1>(x));
}

template<bool Decrypt>
__device__ uint4 mix_columns(uint4 a) {
    return {mix<Decrypt>(a.x), mix<Decrypt>(a.y), mix<Decrypt>(a.z), mix<Decrypt>(a.w)};
}

__device__ uint4 add_key(uint4 a, uint4 b) {
    return {a.x ^ b.x, a.y ^ b.y, a.z ^ b.z, a.w ^ b.w};
}

template<bool Decrypt>
__device__ uint4 aes(uint4 block, const Schedule* schedule) {
    uint4 a = add_key(block, schedule->round[Decrypt ? 10 : 0]);
    for (int i = 1; i < 10; ++i) {
        a = sub_shift<Decrypt>(a);
        if constexpr (Decrypt)
            a = mix_columns<true>(add_key(a, schedule->round[10 - i]));
        else
            a = add_key(mix_columns<false>(a), schedule->round[i]);
    }
    return add_key(sub_shift<Decrypt>(a), schedule->round[Decrypt ? 0 : 10]);
}

__global__ void transform(const Schedule* schedule, const uint4* in, uint4* out, int blocks) {
    const int block = threadIdx.x;
    if (block < blocks)
        out[block] = schedule->decrypt ? aes<true>(in[block], schedule)
                                       : aes<false>(in[block], schedule);
}

void check(cudaError_t status, const char* operation) {
    if (status != cudaSuccess)
        throw std::runtime_error(std::string(operation) + ": " + cudaGetErrorString(status));
}

std::string uuid_string(const cudaUUID_t& uuid) {
    std::ostringstream s;
    s << "GPU-" << std::hex << std::setfill('0');
    for (int i = 0; i < 16; ++i) {
        if (i == 4 || i == 6 || i == 8 || i == 10) s << '-';
        s << std::setw(2) << unsigned(Byte(uuid.bytes[i]));
    }
    return s.str();
}

void identify(const std::string& expected) {
    int count, runtime, driver;
    check(cudaGetDeviceCount(&count), "enumerate CUDA-visible devices");
    if (count != 1)
        throw std::runtime_error("expected one CUDA-visible device, got " + std::to_string(count));
    cudaDeviceProp property{};
    check(cudaGetDeviceProperties(&property, 0), "identify CUDA-visible device");
    check(cudaRuntimeGetVersion(&runtime), "query CUDA runtime version");
    check(cudaDriverGetVersion(&driver), "query CUDA driver version");
    const auto uuid = uuid_string(property.uuid);
    std::cout << "{\"uuid\":" << std::quoted(uuid)
              << ",\"model\":" << std::quoted(property.name)
              << ",\"compute_capability\":[" << property.major << ',' << property.minor
              << "],\"cuda_runtime_version\":" << runtime
              << ",\"cuda_driver_version\":" << driver << '}' << std::endl;
    if (uuid != expected || property.major != 7 || property.minor != 0
        || std::string(property.name).find("V100") == std::string::npos)
        throw std::runtime_error("expected leased V100 " + expected + ", got "
                                 + property.name + " " + uuid);
    check(cudaSetDevice(0), "select leased device");
}

std::vector<Byte> decode(const std::string& hex, size_t bytes) {
    if (hex.size() != bytes * 2 || hex.find_first_not_of("0123456789abcdef") != std::string::npos)
        throw std::runtime_error("invalid hex operand");
    std::vector<Byte> result(bytes);
    for (size_t i = 0; i < bytes; ++i) result[i] = std::stoi(hex.substr(2 * i, 2), nullptr, 16);
    return result;
}

std::string encode(const Byte* data, int length) {
    constexpr char digits[] = "0123456789abcdef";
    std::string result(2 * length, '0');
    for (int i = 0; i < length; ++i) {
        result[2 * i] = digits[data[i] >> 4];
        result[2 * i + 1] = digits[data[i] & 15];
    }
    return result;
}

Word pack(const Byte* p) {
    return Word(p[0]) | (Word(p[1]) << 8) | (Word(p[2]) << 16) | (Word(p[3]) << 24);
}

struct Job {
    std::string id;
    uint4 key;
    bool decrypt, rekey;
    std::vector<Byte> input, expected;
};

Job read_job(const std::string& id) {
    int decrypt, rekey, bytes;
    std::string key, input, expected;
    if (!(std::cin >> decrypt >> rekey >> bytes >> key >> input >> expected)
        || (decrypt != 0 && decrypt != 1) || (rekey != 0 && rekey != 1)
        || (bytes != 16 && bytes != 64 && bytes != max_bytes))
        throw std::runtime_error("malformed benchmark job");
    const auto k = decode(key, 16);
    return {id, {pack(k.data()), pack(k.data() + 4), pack(k.data() + 8), pack(k.data() + 12)},
            decrypt == 1, rekey == 1, decode(input, bytes), decode(expected, bytes)};
}

enum Metric { KeySetup, H2D, Compute, D2H, HostToResult, MetricCount };
using Measurement = std::array<double, MetricCount>;

struct Benchmark {
    cudaStream_t stream{};
    cudaEvent_t event[MetricCount]{};
    Schedule* schedule{};
    uint4 *input{}, *output{};
    Byte *host_input{}, *host_output{};
    int compared{};

    Benchmark() {
        check(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking), "create stream");
        for (auto& e : event) check(cudaEventCreate(&e), "create timing event");
        check(cudaMalloc(&schedule, sizeof(Schedule)), "allocate device key schedule");
        check(cudaMalloc(&input, max_bytes), "allocate device input");
        check(cudaMalloc(&output, max_bytes), "allocate device output");
        check(cudaMallocHost(&host_input, max_bytes), "allocate pinned host input");
        check(cudaMallocHost(&host_output, max_bytes), "allocate pinned host output");
    }

    void release() {
        for (auto e : event) check(cudaEventDestroy(e), "destroy timing event");
        check(cudaFreeHost(host_output), "free pinned host output");
        check(cudaFreeHost(host_input), "free pinned host input");
        check(cudaFree(output), "free device output");
        check(cudaFree(input), "free device input");
        check(cudaFree(schedule), "free device key schedule");
        check(cudaStreamDestroy(stream), "destroy stream");
    }

    void mark(int index) {
        check(cudaEventRecord(event[index], stream), "record timing event");
    }

    double elapsed(int index) {
        float ms;
        check(cudaEventElapsedTime(&ms, event[index], event[index + 1]), "read timing events");
        return double(ms) * 1e6;
    }

    void setup(const Job& job) {
        install<<<1, 1, 0, stream>>>(schedule, job.key, job.decrypt);
        check(cudaGetLastError(), "launch key/direction setup");
    }

    void compare(const Job& job) {
        const auto mismatch = std::mismatch(job.expected.begin(), job.expected.end(), host_output);
        if (mismatch.first != job.expected.end()) {
            std::ostringstream message;
            message << "byte " << (mismatch.first - job.expected.begin()) << ": expected "
                    << encode(&*mismatch.first, 1) << ", got " << encode(mismatch.second, 1);
            throw std::runtime_error(message.str());
        }
        ++compared;
    }

    template<bool Events>
    Measurement run_job(const Job& job) {
        const int bytes = job.input.size(), blocks = bytes / 16;
        Measurement result{};
        Clock::time_point start;
        if constexpr (!Events) start = Clock::now();
        if constexpr (Events) { if (job.rekey) mark(KeySetup); }
        if (job.rekey) setup(job);
        if constexpr (Events) mark(H2D);
        check(cudaMemcpyAsync(input, host_input, bytes, cudaMemcpyHostToDevice, stream), "upload payload");
        if constexpr (Events) mark(Compute);
        transform<<<1, blocks <= 32 ? 32 : 64, 0, stream>>>(schedule, input, output, blocks);
        check(cudaGetLastError(), "launch AES-128-ECB");
        if constexpr (Events) mark(D2H);
        check(cudaMemcpyAsync(host_output, output, bytes, cudaMemcpyDeviceToHost, stream), "download result");
        if constexpr (Events) {
            mark(HostToResult);
            check(cudaEventSynchronize(event[HostToResult]), "complete instrumented job");
            for (int i = job.rekey ? KeySetup : H2D; i < HostToResult; ++i) result[i] = elapsed(i);
        } else {
            check(cudaStreamSynchronize(stream), "complete host-to-result job");
            result[HostToResult] = std::chrono::duration<double, std::nano>(Clock::now() - start).count();
        }
        compare(job);
        return result;
    }

    Measurement sample(const Job& job, int repeats) {
        // Keep CUDA event instrumentation out of the host latency measurement.
        Measurement aggregate{};
        for (int i = 0; i < repeats; ++i) {
            const auto parts = run_job<true>(job);
            for (int j = 0; j < HostToResult; ++j) aggregate[j] += parts[j];
        }
        for (int i = 0; i < repeats; ++i) aggregate[HostToResult] += run_job<false>(job)[HostToResult];
        for (auto& part : aggregate) part /= repeats;
        return aggregate;
    }

    void run(const Job& job, Clock::time_point deadline, int remaining_jobs) {
        compared = 0;
        std::copy(job.input.begin(), job.input.end(), host_input);
        double cached_ns = 0;
        if (!job.rekey) {
            mark(KeySetup);
            setup(job);
            mark(H2D);
            check(cudaEventSynchronize(event[H2D]), "complete cached key/direction setup");
            cached_ns = elapsed(KeySetup);
        }
        for (int i = 0; i < warmups; ++i) run_job<true>(job);
        for (int i = 0; i < warmups; ++i) run_job<false>(job);
        const auto start = Clock::now();
        const auto pilot = sample(job, default_repeats);
        const auto now = Clock::now();
        const double pilot_s = std::chrono::duration<double>(now - start).count();
        const double available_s = std::chrono::duration<double>(deadline - now).count()
                                   / (headroom * remaining_jobs);
        int repeats = default_repeats;
        std::vector<Measurement> results;
        if (pilot_s * (samples - 1) <= available_s) {
            results.push_back(pilot);
        } else {
            const double projected = default_repeats * available_s / (samples * pilot_s);
            if (projected < 1)
                throw std::runtime_error("pilot cannot fit all samples with 2x execution headroom");
            repeats = std::min(default_repeats - 1, int(projected));
        }
        while (results.size() < samples) results.push_back(sample(job, repeats));

        std::cout << "{\"id\":" << std::quoted(job.id) << ",\"compared_invocations\":" << compared
                  << ",\"warmups_per_boundary\":" << warmups << ",\"jobs_per_sample\":" << repeats
                  << ",\"pilot_seconds\":" << pilot_s << ",\"cached_setup_ns\":" << cached_ns
                  << ",\"output_hex\":" << std::quoted(encode(host_output, job.input.size()))
                  << ",\"samples_ns\":[";
        for (size_t i = 0; i < results.size(); ++i) {
            if (i) std::cout << ',';
            std::cout << '[';
            for (int j = 0; j < MetricCount; ++j) {
                if (j) std::cout << ',';
                std::cout << results[i][j];
            }
            std::cout << ']';
        }
        std::cout << "]}" << std::endl;
    }
};
}  // namespace

int main(int argc, char** argv) {
    std::string context = "CUDA benchmark startup";
    try {
        if (argc != 3) throw std::runtime_error("expected leased GPU UUID and remaining seconds");
        size_t used;
        const double seconds = std::stod(argv[2], &used);
        if (argv[2][used] || !std::isfinite(seconds) || seconds <= 0 || seconds > 600)
            throw std::runtime_error("invalid remaining execution budget");
        const auto deadline = Clock::now()
                            + std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>(seconds));
        std::cout << std::setprecision(17);
        identify(argv[1]);
        Benchmark bench;
        int jobs;
        if (!(std::cin >> jobs) || jobs != 10) throw std::runtime_error("expected ten matched jobs");
        for (int i = 0; i < jobs; ++i) {
            context = "job " + std::to_string(i + 1);
            std::string id;
            if (!(std::cin >> id)) throw std::runtime_error("missing job");
            context = id;
            bench.run(read_job(id), deadline, jobs - i);
        }
        context = "CUDA benchmark teardown";
        std::string extra;
        if (std::cin >> extra) throw std::runtime_error("unexpected additional job data");
        bench.release();
        return 0;
    } catch (const std::exception& error) {
        std::cerr << context << ": " << error.what() << '\n';
        return 1;
    }
}
