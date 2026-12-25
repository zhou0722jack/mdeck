#include <atomic>
#include <cassert>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <pthread.h>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>
// The Mac fixture supplies the cycle counter and one-shot wait adapter. The
// production mutex's acquisition, diagnostic and release bodies are intact.
namespace FEXCore::Utils::SpinWaitLock {
constexpr uint64_t CycleCounterFrequency = 1000000000;
inline uint64_t GetCycleCounter() {
    return std::chrono::steady_clock::now().time_since_epoch().count();
}
inline uint32_t OneShotWFEBitComparison(uint32_t* word, uint32_t, uint32_t) {
    return std::atomic_ref<uint32_t>(*word).load(std::memory_order_relaxed);
}
}

namespace LogMan::Msg {
template<typename... Args> void EFmt(const char*, Args...) {}
}
#define LOGMAN_THROW_A_FMT(condition, ...) assert(condition)
#define _WIN32 1
#define ARCHITECTURE_arm64 1
static thread_local uint64_t FixtureTeb;
namespace FEXCore::Utils::WritePriorityMutex {
@MUTEX@
}
using Mutex = FEXCore::Utils::WritePriorityMutex::Mutex;
static Mutex Lock;
static std::atomic<bool> Acquired;
static std::atomic<bool> WaiterStarted;
static std::atomic<bool> Release;
static volatile uint64_t ObservedReturnAddress;

extern "C" void call_with_parent_frame(void (*callback)(), void* frame);
asm(".text\n"
    ".p2align 2\n"
    "_call_with_parent_frame:\n"
    "stp x29, x30, [sp, #-16]!\n"
    "mov x29, x1\n"
    "blr x0\n"
    "ldp x29, x30, [sp], #16\n"
    "ret\n");

__attribute__((noinline)) static void acquire_and_release() {
    uint64_t addresses[4] {};
    Mutex::IosFrameReturnAddresses(addresses);
    for (uint64_t address : addresses) ObservedReturnAddress = address;
    Lock.lock();
    for (uint64_t address : Lock.OwnerRa) ObservedReturnAddress = address;
#if EXPECT_FIXED
    assert(Lock.OwnerRa[0] != 0);
    assert(Lock.OwnerRa[1] == 0 && Lock.OwnerRa[2] == 0 && Lock.OwnerRa[3] == 0);
#endif
    Acquired.store(true, std::memory_order_release);
    while (!Release.load(std::memory_order_acquire)) std::this_thread::yield();
    Lock.unlock();
}

struct StackInfo { uintptr_t Guard; };
static void* on_guarded_stack(void* argument) {
    alignas(16) uint8_t Teb[0x1800] {};
    FixtureTeb = reinterpret_cast<uint64_t>(Teb);
    *reinterpret_cast<uint32_t*>(Teb + 0x48) = 1;
    const auto* info = static_cast<StackInfo*>(argument);
    alignas(16) uint64_t parent[2] {info->Guard + 0x4000, 0x12345678};
    // This aligned, increasing link is under 64 KiB away, exactly what the
    // former walker accepted. The destination is an actual PROT_NONE page.
    const uintptr_t here = reinterpret_cast<uintptr_t>(__builtin_frame_address(0));
    assert(info->Guard > here && info->Guard + 0x4000 - here < 0x10000);
    call_with_parent_frame(acquire_and_release, parent);
    return nullptr;
}

int main() {
    constexpr size_t StackBytes = 1024 * 1024;
    constexpr size_t GuardBytes = 0x10000;
    void* memory = mmap(nullptr, StackBytes + GuardBytes, PROT_READ | PROT_WRITE,
                        MAP_ANON | MAP_PRIVATE, -1, 0);
    assert(memory != MAP_FAILED);
    StackInfo info {reinterpret_cast<uintptr_t>(memory) + StackBytes};
    assert(mprotect(reinterpret_cast<void*>(info.Guard), GuardBytes, PROT_NONE) == 0);
    pthread_attr_t attributes;
    assert(pthread_attr_init(&attributes) == 0);
    assert(pthread_attr_setstack(&attributes, memory, StackBytes) == 0);
    pthread_t owner;
    assert(pthread_create(&owner, &attributes, on_guarded_stack, &info) == 0);
    while (!Acquired.load(std::memory_order_acquire)) std::this_thread::yield();
    std::thread waiter([] {
        alignas(16) uint8_t Teb[0x1800] {};
        FixtureTeb = reinterpret_cast<uint64_t>(Teb);
        *reinterpret_cast<uint32_t*>(Teb + 0x48) = 2;
        WaiterStarted.store(true, std::memory_order_release);
        Lock.lock();
        Lock.unlock();
    });
    while (!WaiterStarted.load(std::memory_order_acquire)) std::this_thread::yield();
    usleep(20000);
    Release.store(true, std::memory_order_release);
    assert(pthread_join(owner, nullptr) == 0);
    waiter.join();
    alignas(16) uint8_t Teb[0x1800] {};
    FixtureTeb = reinterpret_cast<uint64_t>(Teb);
    assert(Lock.try_lock());
    Lock.unlock();
    Lock.lock_shared();
    Lock.unlock_shared();
#if EXPECT_FIXED
    {
        static_assert(alignof(Mutex) == alignof(uint64_t));
        static_assert(offsetof(Mutex, Futex) >= 128);
        static_assert(offsetof(Mutex, OwnerTeb) - offsetof(Mutex, Futex) >= 128);
        *reinterpret_cast<uint32_t*>(Teb + 0x48) = 3;
        const char* ringEnv = std::getenv("MADEIRA_FEX_LOCK_READ_RING");
        const bool ringOn = ringEnv && ringEnv[0] == '1' && ringEnv[1] == '\0';
        auto* depth = reinterpret_cast<uint32_t*>(Teb + 0x16f0);
        auto* stamp = reinterpret_cast<uint64_t*>(Teb + 0x16f8);
        auto ringHolds = [&] {
            unsigned n = 0;
            for (size_t i = 0; i < 16; i++) n += Lock.ReadHolderTeb[i] == FixtureTeb && Lock.ReadHolderTid[i] == 3;
            return n;
        };
        auto ringEmpty = [&] {
            for (size_t i = 0; i < 16; i++) assert(Lock.ReadHolderTeb[i] == 0 && Lock.ReadHolderTid[i] == 0);
        };
        assert(*depth == 0 && *stamp == 0);
        Lock.lock_shared();
        assert(*depth == 1 && *stamp == Lock.IosStampAddress());
        assert(ringHolds() == (ringOn ? 1u : 0u));
        assert(Lock.try_lock_shared());
        assert(*depth == 2 && *stamp == Lock.IosStampAddress());
        assert(ringHolds() == (ringOn ? 2u : 0u));
        Lock.unlock_shared();
        assert(*depth == 1 && *stamp == Lock.IosStampAddress());
        assert(ringHolds() == (ringOn ? 1u : 0u));
        Lock.unlock_shared();
        assert(*depth == 0 && *stamp == 0);
        ringEmpty();
        if (!ringOn) std::puts("PASS lean shared path: TEB stamps kept, global read-holder ring untouched");
        else std::puts("PASS opt-in read-holder ring populated and cleared");
    }
#endif
    assert(pthread_attr_destroy(&attributes) == 0);
    assert(munmap(memory, StackBytes + GuardBytes) == 0);
    std::puts("PASS guarded parent frame, production lock/unlock, shared lock and contending waiter");
}
