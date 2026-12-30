#pragma once
#include <stdint.h>
double sensor_value(const char *key);
double m1_cpu_temperature(void);
typedef void (*NetVisitor)(const char *, uint64_t, uint64_t, void *);
int network_counters(NetVisitor visitor, void *context);
int start_network_usage(int *output_fd);
typedef struct {
    uint64_t footprint, cpu_ticks, start_ticks;
    int readable;
} ProcessUsage;
typedef void (*ProcessVisitor)(int, int, const char *, ProcessUsage, void *);
int visit_process(int pid, ProcessVisitor visitor, void *context);
void process_samples(ProcessVisitor visitor, void *context);

typedef struct { uint32_t user, system, nice, idle; } CPUCounts;
int cpu_counts(CPUCounts *output);
int memory_used(uint64_t *bytes);
int same_user_process(int pid, uint64_t start_ticks);

typedef void (*DriveVisitor)(const char *, const uint8_t *, void *);
void read_nvme_health(DriveVisitor visit, void *context);
