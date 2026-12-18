#include <mach/mach.h>

typedef struct {
    uint32_t user, system, nice, idle;
} Ticks;

static inline int readTicks(Ticks *ticks) {
    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return 0;
    *ticks = (Ticks){cpu.cpu_ticks[CPU_STATE_USER], cpu.cpu_ticks[CPU_STATE_SYSTEM],
                     cpu.cpu_ticks[CPU_STATE_NICE], cpu.cpu_ticks[CPU_STATE_IDLE]};
    return 1;
}

static inline natural_t readCoreTicks(Ticks *ticks, natural_t capacity) {
    processor_info_array_t info;
    natural_t cores;
    mach_msg_type_number_t count;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, &info, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return 0;
    processor_cpu_load_info_t cpu = (processor_cpu_load_info_t)info;
    if (cores > capacity) cores = 0;
    for (natural_t i = 0; i < cores; ++i) {
        natural_t *v = cpu[i].cpu_ticks;
        ticks[i] = (Ticks){v[CPU_STATE_USER], v[CPU_STATE_SYSTEM], v[CPU_STATE_NICE], v[CPU_STATE_IDLE]};
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, count * sizeof(integer_t));
    return cores;
}

typedef struct {
    uint64_t active, wired, compressed;
} MemoryUsage;

static inline int readMemory(MemoryUsage *usage) {
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return 0;
    usage->active = (uint64_t)vm.active_count * vm_page_size;
    usage->wired = (uint64_t)vm.wire_count * vm_page_size;
    usage->compressed = (uint64_t)vm.compressor_page_count * vm_page_size;
    return 1;
}
