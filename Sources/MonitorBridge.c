#include "MonitorBridge.h"
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/mach_time.h>
#include <libproc.h>
#include <sys/sysctl.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

static mach_timebase_info_data_t cached_timebase(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return tb;
}

static void cached_hw(uint64_t *mem_total, vm_size_t *page_size) {
    static uint64_t mem = 0;
    static vm_size_t page = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        size_t size = sizeof(mem);
        sysctlbyname("hw.memsize", &mem, &size, NULL, 0);
        mach_port_t host = mach_host_self();
        host_page_size(host, &page);
        mach_port_deallocate(mach_task_self(), host);
    });
    *mem_total = mem;
    *page_size = page;
}

void pulse_host(PulseHost *out) {
    memset(out, 0, sizeof(*out));
    out->pressure = -1;
    vm_size_t page = 0;
    cached_hw(&out->memory_total, &page);
    mach_port_t host = mach_host_self();
    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count) == KERN_SUCCESS) {
        out->user = cpu.cpu_ticks[CPU_STATE_USER];
        out->system = cpu.cpu_ticks[CPU_STATE_SYSTEM];
        out->idle = cpu.cpu_ticks[CPU_STATE_IDLE];
        out->nice = cpu.cpu_ticks[CPU_STATE_NICE];
        out->cpu_valid = 1;
    }
    vm_statistics64_data_t vm;
    count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS && out->memory_total > 0) {
        uint64_t app_pages = vm.internal_page_count > vm.purgeable_count ? vm.internal_page_count - vm.purgeable_count : 0;
        out->memory_used = (app_pages + vm.wire_count + vm.compressor_page_count) * page;
        if (out->memory_used > out->memory_total) out->memory_used = out->memory_total;
        out->compressed = (uint64_t)vm.compressor_page_count * page;
        out->memory_valid = 1;
    }
    struct xsw_usage swap;
    size_t size = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) == 0) {
        out->swap_used = swap.xsu_used;
        out->swap_valid = 1;
    }
    int pressure = 0;
    size = sizeof(pressure);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, NULL, 0) == 0) out->pressure = pressure;
    mach_port_deallocate(mach_task_self(), host);
}

int pulse_process_path(int32_t pid, char *out, int out_size) {
    if (pid <= 0 || !out || out_size <= 1) return 0;
    int len = proc_pidpath(pid, out, (uint32_t)out_size);
    if (len > 0) return len;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)) {
        const char *name = info.pbi_name[0] ? info.pbi_name : info.pbi_comm;
        return snprintf(out, (size_t)out_size, "%s", name);
    }
    out[0] = '\0';
    return 0;
}

int pulse_process_stats(PulseProcessStat *out, int capacity, int *skipped) {
    *skipped = 0;
    mach_timebase_info_data_t timebase = cached_timebase();
    int needed = proc_listallpids(NULL, 0);
    if (needed <= 0) return -1;
    int allocated = needed + 256;
    pid_t *pids = malloc((size_t)allocated * sizeof(pid_t));
    if (!pids) return -1;
    int total = proc_listallpids(pids, allocated * (int)sizeof(pid_t));
    if (total < 0) { free(pids); return -1; }
    if (total > allocated) total = allocated;
    int written = 0;
    for (int i = 0; i < total; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        if (written >= capacity) { (*skipped)++; continue; }
        /* Check rusage first: it rejects restricted processes in one call and gives CPU ticks + footprint together. */
        struct rusage_info_v4 usage;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) {
            (*skipped)++;
            continue;
        }
        struct proc_bsdinfo bsd;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd)) {
            (*skipped)++;
            continue;
        }
        PulseProcessStat *p = &out[written];
        p->pid = pid;
        p->parent_pid = bsd.pbi_ppid;
        p->start = bsd.pbi_start_tvsec * 1000000 + bsd.pbi_start_tvusec;
        uint64_t ticks = usage.ri_user_time + usage.ri_system_time;
        p->cpu_time = (uint64_t)((__uint128_t)ticks * timebase.numer / timebase.denom);
        p->memory = usage.ri_phys_footprint;
        written++;
    }
    free(pids);
    return written;
}

int pulse_processes(PulseProcess *out, int capacity, int *skipped) {
    *skipped = 0;
    mach_timebase_info_data_t timebase = cached_timebase();
    int needed = proc_listallpids(NULL, 0);
    if (needed <= 0) return -1;
    int allocated = needed + 256;
    pid_t *pids = malloc((size_t)allocated * sizeof(pid_t));
    if (!pids) return -1;
    int total = proc_listallpids(pids, allocated * (int)sizeof(pid_t));
    if (total < 0) { free(pids); return -1; }
    if (total > allocated) total = allocated;
    int written = 0;
    for (int i = 0; i < total; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        if (written >= capacity) { (*skipped)++; continue; }
        struct rusage_info_v4 usage;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) {
            (*skipped)++;
            continue;
        }
        struct proc_bsdinfo bsd;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd)) {
            (*skipped)++;
            continue;
        }
        PulseProcess *p = &out[written];
        p->pid = pid;
        p->parent_pid = bsd.pbi_ppid;
        p->start = bsd.pbi_start_tvsec * 1000000 + bsd.pbi_start_tvusec;
        uint64_t ticks = usage.ri_user_time + usage.ri_system_time;
        p->cpu_time = (uint64_t)((__uint128_t)ticks * timebase.numer / timebase.denom);
        p->memory = usage.ri_phys_footprint;
        p->path[0] = '\0';
        if (proc_pidpath(pid, p->path, sizeof(p->path)) <= 0) {
            snprintf(p->path, sizeof(p->path), "%s", bsd.pbi_name[0] ? bsd.pbi_name : bsd.pbi_comm);
        }
        written++;
    }
    free(pids);
    return written;
}

int pulse_owner(int32_t pid, uint64_t *start) {
    struct proc_bsdinfo info;
    if (pid <= 0 || proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return -1;
    if (start) *start = info.pbi_start_tvsec * 1000000 + info.pbi_start_tvusec;
    return (int)info.pbi_uid;
}
