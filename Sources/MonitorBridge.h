#ifndef PULSE_MONITOR_H
#define PULSE_MONITOR_H
#include <stdint.h>
typedef struct {
    uint64_t user, system, idle, nice;
    uint64_t memory_total, memory_used, compressed, swap_used;
    int cpu_valid, memory_valid, swap_valid, pressure;
} PulseHost;
typedef struct {
    int32_t pid, parent_pid;
    uint64_t start, cpu_time, memory;
    char path[4096];
} PulseProcess;
/* Compact per-process stats without the 4 KB path buffer; paths are cached by (pid, start) in Swift. */
typedef struct {
    int32_t pid, parent_pid;
    uint64_t start, cpu_time, memory;
} PulseProcessStat;
void pulse_host(PulseHost *output);
int pulse_processes(PulseProcess *output, int capacity, int *skipped);
int pulse_process_stats(PulseProcessStat *output, int capacity, int *skipped);
int pulse_process_path(int32_t pid, char *out, int out_size);
/* Owner uid of a live process (or -1 if gone/unreadable); start receives its start time, same units as PulseProcess.start. */
int pulse_owner(int32_t pid, uint64_t *start);
#endif
