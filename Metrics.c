#include "Metrics.h"
#include <IOKit/IOKitLib.h>
#include <libproc.h>
#include <mach/mach.h>
#include <math.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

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

void process_samples(ProcessVisitor visit, void *context) {
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return;
    int capacity = count + 256;
    pid_t *pids = calloc(capacity, sizeof(*pids));
    if (!pids) return;
    count = proc_listallpids(pids, capacity * (int)sizeof(*pids));
    for (int i = 0; i < count && i < capacity; ++i) {
        struct proc_bsdshortinfo info = {0};
        if (proc_pidinfo(pids[i], PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = "";
        proc_pidpath(pids[i], path, sizeof(path));
        struct rusage_info_v0 usage = {0};
        int ok = proc_pid_rusage(pids[i], RUSAGE_INFO_V0, (rusage_info_t *)&usage) == 0;
        ProcessUsage sample = {usage.ri_phys_footprint, usage.ri_user_time + usage.ri_system_time,
                               usage.ri_proc_start_abstime, ok};
        visit(pids[i], info.pbsi_ppid, path, sample, context);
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
