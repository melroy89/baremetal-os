bits 64
default rel

%include "user_abi.inc"
%include "tinyc_abi.inc"

%define SOURCE_MAX 65536
%define READ_MAX 512

USER_EXEC USER_EXEC_JOB, start

%include "tinyc/core.inc"

start:
    mov [cli_argc], edi
    mov [cli_argv], rsi
    test edx, edx                     ; The loader marks saved executables.
    jnz load_program
    cmp edi, 2
    jb usage_error
    mov rbx, [rsi + 8]
    cmp byte [rbx], '-'
    jne .source
    cmp byte [rbx + 1], '-'
    jne .source
    cmp byte [rbx + 2], 0
    jne .help
    dec edi
    add rsi, 8
    cmp edi, 2
    jb usage_error
    mov rbx, [rsi + 8]
    jmp .source
.help:
    cmp edi, 2
    jne .source
    push rsi
    push rdi
    mov rdi, rbx
    call string_length
    cmp esi, 6
    pop rdi
    pop rsi
    jne .source
    cmp dword [rbx + 2], 'help'
    jne .source
    lea rdi, [usage_text]
    call string_length
    mov eax, USER_SYS_WRITE
    int USER_SYSCALL_VECTOR
    xor edi, edi
    jmp exit_program
.source:
    cmp edi, 2
    je .read
    cmp edi, 4
    jne usage_error
    mov rax, [rsi + 16]
    cmp byte [rax], '-'
    jne usage_error
    cmp byte [rax + 1], 'o'
    jne usage_error
    cmp byte [rax + 2], 0
    jne usage_error
    mov rax, [rsi + 24]
    mov [output_path], rax
.read:
    mov [source_path], rbx
    mov rdi, rbx
    call stage_path
    jc source_error
    xor edx, edx
    mov eax, USER_SYS_OPEN_READ
    int USER_SYSCALL_VECTOR
    cmp eax, USER_FILE_HANDLE
    jne source_error
    xor r12d, r12d
.read_block:
    mov edi, USER_FILE_HANDLE
    mov rsi, USER_WORK_PAGE
    mov edx, READ_MAX
    mov eax, USER_SYS_READ
    int USER_SYSCALL_VECTOR
    test eax, eax
    js source_error
    jz .compile
    lea rcx, [r12 + rax]
    cmp rcx, SOURCE_MAX
    ja source_size_error
    lea rdi, [source_bytes]
    add rdi, r12
    mov r12, rcx
    mov rsi, USER_WORK_PAGE
    mov ecx, eax
    rep movsb
    jmp .read_block
.compile:
    mov edi, USER_FILE_HANDLE
    mov eax, USER_SYS_CLOSE
    int USER_SYSCALL_VECTOR
    lea rdi, [source_bytes]
    mov rsi, r12
    lea rdx, [compiled_image + TINYC_HEADER]
    lea rcx, [vm_data]
    lea r8, [vm_meta]
    lea r9, [compile_error]
    call tiny_c_compile
    test eax, eax
    jz show_compile_error
    cmp dword [vm_meta + TC_META_PC_MAIN], -1
    je missing_main
    mov rdi, [output_path]
    test rdi, rdi
    jnz save_program
    mov rax, [source_path]
    lea rbx, [single_arg]
    mov [rbx], rax
    mov [cli_argv], rbx
    mov dword [cli_argc], 1
    lea r12, [compiled_image + TINYC_HEADER]
    jmp run_program

save_program:
    mov rax, TINYC_MAGIC
    mov [compiled_image], rax
    mov eax, [vm_meta + TC_META_CODE_LEN]
    mov [compiled_image + TINYC_CODE_COUNT], eax
    lea r8, [rax * 8 + TINYC_HEADER]
    mov ecx, [vm_meta + TC_META_DATA_END]
    mov [compiled_image + TINYC_DATA_SIZE], ecx
    mov eax, [vm_meta + TC_META_PC_MAIN]
    mov [compiled_image + TINYC_ENTRY], eax
    lea rdx, [compiled_image]
    lea rdi, [rdx + r8]
    lea rax, [r8 + rcx]
    lea rsi, [vm_data]
    rep movsb
    push rax
    mov rdi, [output_path]
    call stage_path
    pop rcx
    jc output_error
    lea rdx, [compiled_image]
    mov eax, TINYC_SYS_PUBLISH
    int USER_SYSCALL_VECTOR
    test eax, eax
    jz .success
    lea rdi, [same_path_text]
    cmp eax, -4
    je diagnostic_error
    jmp output_error
.success:
    xor edi, edi
    jmp exit_program

load_program:
    mov rbx, TINYC_PAYLOAD_BASE
    mov eax, [rbx + TINYC_CODE_COUNT]
    mov [vm_meta + TC_META_CODE_LEN], eax
    mov ecx, [rbx + TINYC_DATA_SIZE]
    mov [vm_meta + TC_META_DATA_END], ecx
    mov eax, [rbx + TINYC_ENTRY]
    mov [vm_meta + TC_META_PC_MAIN], eax
    lea r12, [rbx + TINYC_HEADER]
    mov eax, [vm_meta + TC_META_CODE_LEN]
    lea rsi, [r12 + rax * 8]
    lea rdi, [vm_data]
    rep movsb

run_program:
    mov dword [vm_meta + TC_META_SEED], 0x13579bdf
    mov eax, [vm_meta + TC_META_PC_MAIN]
    mov ecx, [vm_meta + TC_META_CODE_LEN]
    sub ecx, eax
    cmp ecx, 3
    jb .execute
    cmp dword [r12 + rax * 8 + 8], OP_POP_ARG
    jne .execute
    cmp dword [r12 + rax * 8 + 16], OP_POP_ARG
    jne .execute
    call pack_arguments
    jc argument_error
.execute:
    mov rdi, r12
    lea rsi, [vm_data]
    lea rdx, [vm_meta]
    mov ecx, [vm_meta + TC_META_PC_MAIN]
    xor r9d, r9d
    call tiny_c_exec
    mov edi, eax
    test edx, edx
    jz exit_program
    lea rdi, [tc_vm_err]
    jmp diagnostic_error

; Build a C argv table with 32-bit data-arena offsets and a null terminator.
pack_arguments:
    mov ebx, [vm_meta + TC_META_DATA_END]
    mov r8d, [cli_argc]
    mov [tc_cli_argc], r8d
    mov [tc_cli_argv], ebx
    lea r9d, [rbx + r8 * 4 + 4]
    mov r10, [cli_argv]
    lea r11, [vm_data]
    cmp r9d, TINYC_MAX_DATA
    ja .full
    xor edx, edx
.next:
    cmp edx, r8d
    jae .done
    mov rdi, [r10 + rdx * 8]
    call string_length
    inc esi
    lea eax, [r9 + rsi]
    cmp eax, TINYC_MAX_DATA
    ja .full
    mov [r11 + rbx], r9d
    add ebx, 4
    mov ecx, esi
    mov rsi, rdi
    lea rdi, [r11 + r9]
    mov r9d, eax
    rep movsb
    inc edx
    jmp .next
.done:
    mov dword [r11 + rbx], 0
    add r9d, 7
    and r9d, -8
    mov [vm_meta + TC_META_DATA_END], r9d
    clc
    ret
.full:
    stc
    ret

; Publish and open take a single-page path snapshot.
stage_path:
    call string_length
    lea rax, [rsi - 1]
    cmp rax, 1022
    ja .bad
    mov rcx, rsi
    mov rsi, rdi
    mov rdi, USER_WORK_PAGE
    rep movsb
    mov rdi, USER_WORK_PAGE
    mov rsi, rax
    inc rsi
    clc
    ret
.bad:
    stc
    ret

string_length:
    xor esi, esi
.next:
    cmp byte [rdi + rsi], 0
    je .done
    inc esi
    jmp .next
.done:
    ret

usage_error:
    lea rdi, [usage_text]
    jmp diagnostic_error
source_error:
    lea rdi, [source_text]
    jmp diagnostic_error
source_size_error:
    lea rdi, [size_text]
    jmp diagnostic_error
show_compile_error:
    lea rdi, [compile_error]
    jmp diagnostic_error
missing_main:
    lea rdi, [main_text]
    jmp diagnostic_error
argument_error:
    lea rdi, [argument_text]
    jmp diagnostic_error
output_error:
    lea rdi, [output_text]
diagnostic_error:
    call string_length
    cmp esi, TINYC_DIAG_MAX
    jbe .bounded
    mov esi, TINYC_DIAG_MAX
.bounded:
    mov rcx, rsi
    mov rsi, rdi
    mov rdi, USER_WORK_PAGE
    rep movsb
    mov rsi, rdi
    mov rdi, USER_WORK_PAGE
    sub rsi, rdi
    mov eax, TINYC_SYS_DIAGNOSTIC
    int USER_SYSCALL_VECTOR
    mov edi, 1
exit_program:
    mov eax, USER_SYS_EXIT
    int USER_SYSCALL_VECTOR
    ud2

; VM system calls receive offsets, never native pointers.
tc_os_call:
    cmp edx, 2
    jne .invalid
    mov rax, [rsi]
    mov rdx, [rsi + 8]
    cmp rax, 16
    jb .invalid
    cmp rax, 32768
    ja .invalid
    mov r8d, 32768
    sub r8, rax
    cmp rdx, r8
    ja .invalid
    add rcx, rax
    cmp edi, SYS_READ_STDIN
    je .read
    cmp edi, SYS_WRITE_STDOUT
    jne .invalid
    cmp rdx, 4096
    jbe .write
    mov edx, 4096
.write:
    mov rsi, rcx
    mov rdi, USER_WORK_PAGE
    mov rcx, rdx
    rep movsb
    mov rdi, USER_WORK_PAGE
    mov rsi, rdx
    mov eax, USER_SYS_WRITE
    int USER_SYSCALL_VECTOR
    ret
.read:
    push rcx
    mov rsi, rdx
    cmp rsi, READ_MAX
    jbe .read_chunk
    mov esi, READ_MAX
.read_chunk:
    mov rdi, USER_WORK_PAGE
    mov eax, USER_SYS_READ_STDIN
    int USER_SYSCALL_VECTOR
    pop rdi
    test eax, eax
    jle .read_done
    mov rcx, rax
    mov rsi, USER_WORK_PAGE
    rep movsb
.read_done:
    ret
.invalid:
    mov rax, -1
    ret

usage_text:      db "Usage: tinyc [--] SOURCE [-o OUTPUT]", 10, 0
source_text:     db "Tiny C: could not read source.", 0
size_text:       db "Tiny C: source exceeds 64 KiB.", 0
main_text:       db "Tiny C: missing main function.", 0
argument_text:   db "Tiny C: arguments exceed available data space.", 0
output_text:     db "Tiny C: could not save executable.", 0
same_path_text:  db "Tiny C: source and output refer to the same file.", 0

%assign ARENA_VSTART TINYC_ARENA_BASE
section .scratch nobits start=ARENA_VSTART
alignb 8
cli_argv:        resq 1
source_path:     resq 1
output_path:     resq 1
single_arg:      resq 2
cli_argc:        resd 1
tc_cli_argc:     resd 1
tc_cli_argv:     resd 1
vm_meta:         resb 64
compile_error:   resb 128
alignb 8
vm_data:         resb TC_DATA_TOTAL
alignb 512
compiled_image:  resb TINYC_MAX_IMAGE
source_bytes:    resb SOURCE_MAX
alignb 8
%include "tinyc/state.inc"
%if TC_MAX_CODE != TINYC_MAX_OPS || TC_DATA_STATIC_MAX != TINYC_MAX_DATA
    %error Tiny C compiler limits differ from the executable loader
%endif
%if ($-$$) > TINYC_ARENA_PAGES * 4096
    %error Tiny C scratch space exceeds its job mapping
%endif
