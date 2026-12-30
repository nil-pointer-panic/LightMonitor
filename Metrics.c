#include "Metrics.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach.h>
#include <math.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <util.h>

// AppleSMC user-client parameter ABI. Only key metadata and key reads are issued.
typedef struct {
    uint32_t key;
    struct { uint8_t major, minor, build, reserved; uint16_t release; } version;
    struct { uint16_t version, length; uint32_t cpu, gpu, memory; } limits;
    struct { uint32_t size, type; uint8_t attributes; } info;
    uint8_t result, status, command;
    uint32_t argument;
    uint8_t bytes[32];
} SMCRequest;
_Static_assert(sizeof(SMCRequest) == 80, "Unexpected SMC ABI");
static uint32_t fourcc(const char *s) {
    return (uint32_t)s[0]<<24 | (uint32_t)s[1]<<16 | (uint32_t)s[2]<<8 | (uint8_t)s[3];
}
static io_connect_t smc;
static int smc_call(SMCRequest *request, SMCRequest *response) {
    size_t size = sizeof(*response);
    kern_return_t rc = IOConnectCallStructMethod(smc, 2, request, sizeof(*request), response, &size);
    if (rc != KERN_SUCCESS) { IOServiceClose(smc); smc = 0; return 0; }
    return size == sizeof(*response) && response->result == 0;
}
// Accessed only by the serial sampling queue.
double sensor_value(const char *name) {
    if (!smc) {
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (!service) return NAN;
        kern_return_t rc = IOServiceOpen(service, mach_task_self(), 0, &smc);
        IOObjectRelease(service);
        if (rc != KERN_SUCCESS) return NAN;
    }
    SMCRequest req = {.key = fourcc(name), .command = 9}, res = {0};
    if (!smc_call(&req, &res) || res.info.size > 32) return NAN;
    uint32_t type = res.info.type, size = res.info.size;
    req.info.size = size; req.command = 5;
    if (!smc_call(&req, &res)) return NAN;
    if (type == fourcc("flt ") && size == 4) { float f; memcpy(&f, res.bytes, 4); return f; }
    if (size == 1 && type == fourcc("ui8 ")) return res.bytes[0];
    uint16_t raw = (uint16_t)res.bytes[0] << 8 | res.bytes[1];
    if (size == 2 && type == fourcc("sp78")) return (int16_t)raw / 256.0;
    if (size == 2 && type == fourcc("fpe2")) return raw / 4.0;
    return NAN;
}

// Optional read-only IOHID temperature source for M1. Resolve the private
// entry points once so missing symbols do not prevent the app from launching.
double m1_cpu_temperature(void) {
    typedef CFTypeRef (*CreateClient)(CFAllocatorRef);
    typedef int (*SetMatching)(CFTypeRef, CFDictionaryRef);
    typedef CFArrayRef (*CopyServices)(CFTypeRef);
    typedef CFTypeRef (*CopyProperty)(CFTypeRef, CFStringRef);
    typedef CFTypeRef (*CopyEvent)(CFTypeRef, int64_t, int32_t, int64_t);
    typedef double (*EventFloat)(CFTypeRef, int32_t);
    static int resolved;
    static CFTypeRef client;
    static CopyServices services_for;
    static CopyProperty property;
    static CopyEvent event_for;
    static EventFloat event_float;

    // Hardware.read is called on the existing serial sampling queue.
    if (!resolved) {
        resolved = 1;
        CreateClient create = (CreateClient)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
        SetMatching match = (SetMatching)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientSetMatching");
        services_for = (CopyServices)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
        property = (CopyProperty)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyProperty");
        event_for = (CopyEvent)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyEvent");
        event_float = (EventFloat)dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
        if (!create || !match || !services_for || !property || !event_for || !event_float) return NAN;
        int page = 0xff00, usage = 5;  // Apple vendor / temperature sensor.
        CFNumberRef page_number = CFNumberCreate(NULL, kCFNumberIntType, &page);
        CFNumberRef usage_number = CFNumberCreate(NULL, kCFNumberIntType, &usage);
        if (page_number && usage_number) {
            const void *keys[] = {CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage")};
            const void *values[] = {page_number, usage_number};
            CFDictionaryRef filter = CFDictionaryCreate(NULL, keys, values, 2,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            if (filter) {
                client = create(NULL);
                if (client) match(client, filter);
                CFRelease(filter);
            }
        }
        if (page_number) CFRelease(page_number);
        if (usage_number) CFRelease(usage_number);
    }
    if (!client) return NAN;
    CFArrayRef services = services_for(client);
    if (!services) return NAN;
    double sum = 0;
    CFIndex valid = 0;
    enum { temperature_event = 15, temperature_field = temperature_event << 16 };
    for (CFIndex i = 0, count = CFArrayGetCount(services); i < count; ++i) {
        CFTypeRef service = CFArrayGetValueAtIndex(services, i);
        CFTypeRef product = property(service, CFSTR("Product"));
        if (!product) continue;
        int cpu_sensor = CFGetTypeID(product) == CFStringGetTypeID() &&
            (CFStringHasPrefix((CFStringRef)product, CFSTR("pACC MTR Temp Sensor")) ||
             CFStringHasPrefix((CFStringRef)product, CFSTR("eACC MTR Temp Sensor")));
        CFRelease(product);
        if (!cpu_sensor) continue;
        CFTypeRef event = event_for(service, temperature_event, 0, 0);
        if (!event) continue;
        double value = event_float(event, temperature_field);
        CFRelease(event);
        if (value >= 1 && value <= 125) { sum += value; ++valid; }
    }
    CFRelease(services);
    if (valid) return sum / (double)valid;
    return NAN;
}

int network_counters(NetVisitor visit, void *context) {
    int mib[] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t size = 0;
    if (sysctl(mib, 6, NULL, &size, NULL, 0) || !size) return 0;
    char *buffer = malloc(size);
    if (!buffer) return 0;
    if (sysctl(mib, 6, buffer, &size, NULL, 0)) { free(buffer); return 0; }
    for (size_t pos = 0; pos + sizeof(struct rt_msghdr) <= size;) {
        const struct rt_msghdr *msg = (void *)(buffer + pos);
        if (!msg->rtm_msglen || msg->rtm_msglen > size - pos) break;
        if (msg->rtm_type == RTM_IFINFO2 && msg->rtm_msglen >= sizeof(struct if_msghdr2)) {
            const struct if_msghdr2 *iface = (const void *)msg;
            char name[IF_NAMESIZE];
            if ((iface->ifm_flags & IFF_UP) && if_indextoname(iface->ifm_index, name))
                visit(name, iface->ifm_data.ifi_ibytes, iface->ifm_data.ifi_obytes, context);
        }
        pos += msg->rtm_msglen;
    }
    free(buffer);
    return 1;
}

// A terminal keeps nettop line-buffered, avoids its busy loop on stdin EOF and
// sends SIGHUP if the monitor exits. Request process byte deltas only, no endpoints.
int start_network_usage(int *output_fd) {
    char *const args[] = {"nettop", "-P", "-n", "-x", "-d", "-s", "2", "-L", "0",
                          "-J", "bytes_in,bytes_out", NULL};
    char *const env[] = {"LC_ALL=C", "PATH=/usr/bin:/bin", NULL};
    sigset_t empty;
    sigemptyset(&empty);
    struct sigaction action = {.sa_handler = SIG_DFL};
    int fd = -1;
    pid_t child = forkpty(&fd, NULL, NULL, NULL);
    if (child == 0) {
        // Only async-signal-safe operations between fork and exec.
        sigaction(SIGHUP, &action, NULL);
        sigaction(SIGTERM, &action, NULL);
        sigprocmask(SIG_SETMASK, &empty, NULL);
        execve("/usr/bin/nettop", args, env);
        _exit(127);
    }
    if (child < 0) return -1;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, O_NONBLOCK);
    *output_fd = fd;
    return child;
}

int visit_process(int pid, ProcessVisitor visit, void *context) {
    struct proc_bsdshortinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    char path[PROC_PIDPATHINFO_MAXSIZE] = "";
    proc_pidpath(pid, path, sizeof(path));
    struct rusage_info_v0 usage = {0};
    int ok = proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage) == 0;
    ProcessUsage sample = {usage.ri_phys_footprint, usage.ri_user_time + usage.ri_system_time,
                           usage.ri_proc_start_abstime, ok};
    visit(pid, info.pbsi_ppid, path, sample, context);
    return info.pbsi_ppid;
}

void process_samples(ProcessVisitor visit, void *context) {
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return;
    int capacity = count + 256;
    pid_t *pids = calloc(capacity, sizeof(*pids));
    if (!pids) return;
    count = proc_listallpids(pids, capacity * (int)sizeof(*pids));
    for (int i = 0; i < count && i < capacity; ++i) {
        visit_process(pids[i], visit, context);
    }
    free(pids);
}

int cpu_counts(CPUCounts *out) {
    host_cpu_load_info_data_t load;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    host_t host = mach_host_self();
    kern_return_t rc = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&load, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (rc != KERN_SUCCESS || count != HOST_CPU_LOAD_INFO_COUNT) return 0;
    *out = (CPUCounts){load.cpu_ticks[CPU_STATE_USER], load.cpu_ticks[CPU_STATE_SYSTEM],
                       load.cpu_ticks[CPU_STATE_NICE], load.cpu_ticks[CPU_STATE_IDLE]};
    return 1;
}

// Exclude file-backed caches and purgeable pages. Count compressed memory
// at its actual physical size, not at the original uncompressed size.
int memory_used(uint64_t *bytes) {
    vm_statistics64_data_t vm = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    host_t host = mach_host_self();
    kern_return_t rc = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (rc != KERN_SUCCESS || count < HOST_VM_INFO64_COUNT) return 0;
    uint64_t pages = (uint64_t)vm.wire_count + vm.compressor_page_count;
    if (vm.internal_page_count > vm.purgeable_count)
        pages += vm.internal_page_count - vm.purgeable_count;
    *bytes = pages * vm_kernel_page_size;
    return 1;
}

// The application list may have changed while a confirmation is on screen.
int same_user_process(int pid, uint64_t start_ticks) {
    struct proc_bsdshortinfo info = {0};
    struct rusage_info_v0 usage = {0};
    return pid > 1 && pid != getpid() && start_ticks != 0 &&
        proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
        info.pbsi_uid == geteuid() &&
        proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage) == 0 &&
        usage.ri_proc_start_abstime == start_ticks;
}

#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <IOKit/IOCFPlugIn.h>

// Use the driver's read-only SMART page. No device paths, admin helper or writes.
static void visit_nvme(io_service_t service, DriveVisitor visit, void *context) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(service, kIONVMeSMARTUserClientTypeID,
            kIOCFPlugInInterfaceID, &plugin, &score) != kIOReturnSuccess || !plugin) return;
    IONVMeSMARTInterface **smart = NULL;
    HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                                               (LPVOID *)&smart);
    if (result == 0 && smart) {
        NVMeSMARTData log = {0};
        _Static_assert(sizeof(log) == 512, "NVMe SMART page must be 512 bytes");
        if ((*smart)->SMARTReadData(smart, &log) == kIOReturnSuccess) {
            char disk[64] = "";
            CFTypeRef name = IORegistryEntrySearchCFProperty(service, kIOServicePlane, CFSTR("BSD Name"),
                                    kCFAllocatorDefault, kIORegistryIterateRecursively);
            if (name && CFGetTypeID(name) == CFStringGetTypeID())
                CFStringGetCString((CFStringRef)name, disk, sizeof(disk), kCFStringEncodingUTF8);
            if (name) CFRelease(name);
            visit(disk, (const uint8_t *)&log, context);
        }
        (*smart)->Release(smart);
    }
    IODestroyPlugInInterface(plugin);
}

void read_nvme_health(DriveVisitor visit, void *context) {
    CFMutableDictionaryRef match = IOServiceMatching("IOService");
    if (!match) return;
    const void *key = CFSTR("NVMe SMART Capable");
    const void *value = kCFBooleanTrue;
    CFDictionaryRef props = CFDictionaryCreate(NULL, &key, &value, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(match, CFSTR("IOPropertyMatch"), props);
    CFRelease(props);
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) != KERN_SUCCESS) return;
    io_service_t device;
    while ((device = IOIteratorNext(iterator))) {
        visit_nvme(device, visit, context);
        IOObjectRelease(device);
    }
    IOObjectRelease(iterator);
}
