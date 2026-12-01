; Single foreground document. The gap separates bytes before and after the
; cursor. Persistent offsets are logical byte offsets, independent of growth.
bits 64
default rel
%include "user_abi.inc"
org USER_TUI_BASE
dq USER_TUI_MAGIC
jmp start

struc editor
 .capacity: resq 1             ; End of document storage, clipboard follows.
 .mapped: resq 1               ; End of allocated heap.
 .clip: resq 1
 .top: resq 1                  ; First visible logical line.
 .left: resq 1                 ; Horizontal viewport origin in display cells.
 .status: resq 1
 .saved_history: resq 1
 .history: resq 1
 .applied: resq 1
 .last: resd 1
 .cursor_row: resd 1
 .cursor_col: resd 1
 .dirty: resb 1
 .existing: resb 1
 .crlf: resb 1
 .exit_save: resb 1
 .path: resb 1024
 .query: resb 256
 .input: resb 1024
 .keybytes: resb 8
 .cells: resb 78
 .label: resb 192
 .prompt_col: resd 1
 .title: resb 1026
endstruc
%if editor_size > 4096
    %error Editor state exceeds its page
%endif
; Reserve whole pages for syscall buffers. Each output row is compared with
; its previous rendering before sending anything to the console.
%define ROW 4096
%define CACHE 8192
%define JOURNAL (CACHE + 24*4096)
%define HISTORY_BYTES 65536
%define DOCUMENT (JOURNAL + HISTORY_BYTES)

start:
    cmp edi, 2
    jne usage
    mov rbx, [rsi+8]
    mov eax, USER_SYS_GROW
    int 0x80
    test rax, rax
    js memory_error
    mov rbp, rax
    lea rax, [rbp+4096]
    mov [rbp+editor.mapped], rax
    lea r12, [rbp+DOCUMENT]        ; Document base.
    mov rdi, r12
    call map_until
    jc memory_error
    mov [rbp+editor.capacity], r12
    mov r13, r12                   ; First byte of gap.
    mov r14, r12                   ; End of gap.
    mov rsi, rbx
    lea rdi, [rbp+editor.path]
    call copy_string
    lea rdi, [rbp+editor.path]
    call open_path
    cmp rax, -3
    je .loaded
    test rax, rax
    js read_error
    mov byte [rbp+editor.existing], 1
.read:
    mov edi, USER_FILE_HANDLE
    lea rsi, [rbp+ROW]
    mov edx, 512
    mov eax, USER_SYS_READ
    int 0x80
    test rax, rax
    js read_error
    jz .close
    push rax
    mov rdi, rax
    call reserve_gap
    pop rcx
    jc memory_error
    lea rsi, [rbp+ROW]
    mov rdi, r13
    rep movsb
    mov r13, rdi
    jmp .read
.close:
    mov edi, USER_FILE_HANDLE
    mov eax, USER_SYS_CLOSE
    int 0x80
    mov rsi, r12
.validate:
    cmp rsi, r13
    jae .rewind
    cmp byte [rsi], 13
    jne .decode
    lea rax, [rsi+1]
    cmp rax, r13
    jae .decode
    cmp byte [rax], 10
    jne .decode
    mov byte [rbp+editor.crlf], 1
.decode:
    mov rdi, r13
    call decode
    jc encoding_error
    add rsi, rcx
    jmp .validate
.rewind:
    xor edi, edi
    call seek
.loaded:
    call draw
.loop:
    call key
    mov ebx, eax
    call dispatch
    mov [rbp+editor.last], ebx
    call draw
    jmp .loop

usage:
    lea rdi, [rel usage_text]
    jmp failure
read_error:
    lea rdi, [rel read_text]
    jmp failure
encoding_error:
    lea rdi, [rel encoding_text]
    jmp failure
memory_error:
    lea rdi, [rel memory_text]
failure:
    call puts
    mov edi, 1
    jmp exit_app
success:
    xor edi, edi
exit_app:
    mov eax, USER_SYS_EXIT
    int 0x80

; Map through the exclusive address rdi. Successfully mapped pages can be
; reused after an allocation failure.
map_until:
    cmp [rbp+editor.mapped], rdi
    jae .ok
    mov eax, USER_SYS_GROW
    int 0x80
    test rax, rax
    js .failed
    add qword [rbp+editor.mapped], 4096
    jmp map_until
.ok:
    clc
    ret
.failed:
    lea rax, [rel memory_text]
    mov [rbp+editor.status], rax
    stc
    ret

reserve_gap:
    mov rax, r14
    sub rax, r13
    sub rdi, rax
    jbe .ok
    add rdi, 4095
    and rdi, -4096
    mov r8, rdi
    mov rsi, [rbp+editor.capacity]
    add rsi, [rbp+editor.clip]
    add rdi, rsi
    call map_until
    jc .done
    mov rcx, rsi
    sub rcx, r14
    dec rsi
    dec rdi
    std
    rep movsb
    cld
    add r14, r8
    add [rbp+editor.capacity], r8
.ok:
    clc
.done:
    ret

; Move the gap to logical offset rdi.
seek:
    lea rax, [r12+rdi]
    cmp rax, r13
    jae .forward
    mov rcx, r13
    sub rcx, rax
    lea rsi, [r13-1]
    lea rdi, [r14-1]
    sub r14, rcx
    mov r13, rax
    std
    rep movsb
    cld
    ret
.forward:
    mov rcx, rax
    sub rcx, r13
    mov rdi, r13
    mov rsi, r14
    add r14, rcx
    mov r13, rax
    rep movsb
    ret

; Logical offset rax -> physical pointer rsi and exclusive span limit rdi.
span:
    lea rsi, [r12+rax]
    mov rdi, r13
    cmp rsi, r13
    jb .done
    sub rsi, r13
    add rsi, r14
    mov rdi, [rbp+editor.capacity]
.done:
    ret
length:
    mov rax, [rbp+editor.capacity]
    sub rax, r14
    add rax, r13
    sub rax, r12
    ret
position:
    mov rax, r13
    sub rax, r12
    ret

key:
    mov eax, USER_SYS_KEY
    int 0x80
    test eax, eax
    js key
    ret
strlen:
    xor esi, esi
.next:
    cmp byte [rdi+rsi], 0
    je .done
    inc esi
    jmp .next
.done:
    ret
puts:
    call strlen
    mov rdx, rsi
.next:
    mov esi, edi
    and esi, 4095
    neg esi
    add esi, 4096
    cmp rsi, rdx
    cmova rsi, rdx
    mov eax, USER_SYS_WRITE
    int 0x80
    test rax, rax
    js .done
    sub rdx, rsi
    lea rdi, [rdi+rsi]
    jnz .next
.done:
    ret
copy_string:
    lodsb
    stosb
    test al, al
    jnz copy_string
    ret
open_path:
    call strlen
    xor edx, edx
    mov eax, USER_SYS_OPEN_TEXT
    int 0x80
    ret

%include "apps/edit/utf8.inc"
%include "apps/edit/view.inc"
%include "apps/edit/actions.inc"

usage_text: db "Usage: edit PATH",10,0
read_text: db "Cannot read file.",10,0
encoding_text: db "Invalid UTF-8. File kept unchanged.",10,0
memory_text: db "Out of memory.",0

%if ($-$$) > USER_TUI_MAX
    %error Editor exceeds the foreground app image limit
%endif
