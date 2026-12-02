; Boost permission only: Intel SDM IA32_MISC_ENABLE[38]; AMD APM HWCR.CpbDis[25].
; CPUID.6:EAX[1] (Intel) or CPUID.80000007:EDX[9] (AMD) gates control.
%define PM_INTEL       1
%define PM_APERF       2
%define PM_TURBO       4
%define PM_AMD         8
%define PM_VIRTUAL     16
%define MSR_MISC_ENABLE 0x1a0
%define MSR_AMD_HWCR    0xc0010015
%define INTEL_BOOST_DISABLE 38
%define AMD_BOOST_DISABLE   25
