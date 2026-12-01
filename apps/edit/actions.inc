%define TYPING_GROUP 0x300

dispatch:
    mov qword [rbp+editor.status], 0
    cmp ebx, 24
    je quit
    cmp ebx, 15
    je save
    cmp ebx, 6
    je find_text
    cmp ebx, 23
    je find_text
    cmp ebx, 11
    je cut_line
    cmp ebx, 21
    je paste
    cmp ebx, 7
    je help
    cmp ebx, KEY_ALT + 'u'
    je undo
    cmp ebx, KEY_ALT + 'e'
    je redo
    cmp ebx, KEY_PAGE_UP
    je page_up
    cmp ebx, KEY_PAGE_DOWN
    je page_down
    cmp ebx, KEY_UP
    je up
    cmp ebx, KEY_DOWN
    je down
    cmp ebx, KEY_LEFT
    je left
    cmp ebx, KEY_RIGHT
    je right
    cmp ebx, KEY_HOME
    je home
    cmp ebx, KEY_END
    je end_line
    cmp ebx, KEY_DELETE
    je delete
    cmp ebx, 8
    je backspace
    cmp ebx, 127
    je backspace
    cmp ebx, 13
    je newline
    cmp ebx, 10
    je newline
    cmp ebx, 9
    je type_byte
    cmp ebx, 32
    jb .done
    cmp ebx, 255
    jbe type_byte
.done:
    ret

right:
    call position
    call unit
    add rax, rcx
    jmp move
left:
    call position
    call previous
    jmp move
home:
    call position
    call bol
    jmp move
end_line:
    call position
.next:
    call unit
    test edx, edx
    js move
    add rax, rcx
    jmp .next
move:
    mov rdi, rax
    jmp seek
page_up:
    mov eax, -20
    jmp vertical
page_down:
    mov eax, 20
    jmp vertical
up:
    mov eax, -1
    jmp vertical
down:
    mov eax, 1
vertical:
    push rax
    call cursor_line
    mov r10, r9
    mov rax, r11
    pop r11
.lines:
    test r11d, r11d
    jz .column
    js .back
    call next_line
    dec r11d
    jmp .lines
.back:
    test rax, rax
    jz .column
    dec rax
    call bol
    inc r11d
    jmp .lines
.column:
    xor r9d, r9d
.next:
    cmp r9, r10
    jae move
    call unit
    test edx, edx
    js move
    add r9, rdx
    cmp r9, r10
    ja move
    add rax, rcx
    jmp .next

newline:
    lea rsi, [rel linebreak+1]
    mov ecx, 1
    cmp byte [rbp+editor.crlf], 0
    je insert
    dec rsi
    inc ecx
    jmp insert
type_byte:
    lea rsi, [rbp+editor.keybytes]
    mov [rsi], bl
    mov ecx, 1
    cmp bl, 128
    jb .insert
    cmp bl, 0xc2
    jb .done
    cmp bl, 0xf4
    ja .done
    mov edx, 2
    cmp bl, 0xe0
    jb .tail
    inc edx
    cmp bl, 0xf0
    jb .tail
    inc edx
.tail:
    call key
    cmp eax, 128
    jb .replay
    cmp eax, 191
    ja .replay
    mov [rsi+rcx], al
    inc ecx
    cmp ecx, edx
    jb .tail
    lea rdi, [rsi+rcx]
    call decode
    jc .done
.insert:
    mov ebx, TYPING_GROUP           ; Typing group, distinct from key codes.
    jmp insert
.replay:
    mov ebx, eax
    jmp dispatch
.done:
    ret

insert:
    push rsi
    push rcx
    mov rdi, rcx
    call reserve_gap
    pop rcx
    pop rsi
    jc .done
    xor edx, edx
    call record
    mov rdi, r13
    rep movsb
    mov r13, rdi
    mov byte [rbp+editor.dirty], 1
.done:
    ret
delete:
    call position
    call unit
    test ecx, ecx
    jz .done
    jmp erase
.done:
    ret
backspace:
    cmp r13, r12
    je delete.done
    call left
    jmp delete
erase:
    mov rsi, r14
    mov edx, 1
    call record
    add r14, rcx
    mov byte [rbp+editor.dirty], 1
    ret

cut_line:
    call position
    call bol
    mov r10, rax
    call next_line
    sub rax, r10
    jz .done
    mov r11, rax
    xor eax, eax
    cmp dword [rbp+editor.last], 11
    jne .clip
    mov rax, [rbp+editor.clip]
.clip:
    mov rdi, [rbp+editor.capacity]
    add rdi, rax
    push rdi
    add rdi, r11
    call map_until
    pop r8
    jc .done
    mov rdi, r10
    call seek
    mov rdi, r8
    mov rcx, r11
    mov rsi, r14
    rep movsb
    sub rdi, [rbp+editor.capacity]
    mov [rbp+editor.clip], rdi
    mov rcx, r11
    jmp erase
.done:
    ret
paste:
    mov rdi, [rbp+editor.clip]
    test rdi, rdi
    jz .done
    call reserve_gap
    jc .done
    mov rsi, [rbp+editor.capacity]
    mov rcx, [rbp+editor.clip]
    jmp insert
.done:
    ret

; Bounded undo journal: position, payload length, insertion/deletion, bytes,
; and a reverse length. When a record cannot fit, retire older history.
record:
    push rsi
    push rcx
    push rdi
    mov r8, [rbp+editor.applied]
    cmp r8, [rbp+editor.saved_history]
    jae .branch
    mov qword [rbp+editor.saved_history], -1
.branch:
    cmp rcx, HISTORY_BYTES-32
    ja .forget
    lea rax, [r8+rcx+32]
    cmp rax, HISTORY_BYTES
    jbe .room
    mov qword [rbp+editor.saved_history], -1
    xor r8d, r8d
.room:
    lea rdi, [rbp+r8+JOURNAL]
    mov rax, r13
    sub rax, r12
    cmp ebx, TYPING_GROUP
    jne .new
    cmp ebx, [rbp+editor.last]
    jne .new
    test r8, r8
    jz .new
    mov r9, [rdi-8]
    mov r10, rdi
    sub r10, r9
    mov r11, [r10]
    add r11, [r10+8]
    cmp rax, r11
    jne .new
    add [r10+8], rcx
    sub rdi, 8
    add r9, rcx
    jmp .payload
.new:
    mov [rdi], rax
    mov [rdi+8], rcx
    mov [rdi+16], rdx
    add rdi, 24
    lea r9, [rcx+32]
.payload:
    rep movsb
    mov [rdi], r9
    lea r8, [rdi+8-JOURNAL]
    sub r8, rbp
    jmp .end
.forget:
    mov qword [rbp+editor.saved_history], -1
    xor r8d, r8d
.end:
    mov [rbp+editor.applied], r8
    mov [rbp+editor.history], r8
    pop rdi
    pop rcx
    pop rsi
    ret
undo:
    mov r8, [rbp+editor.applied]
    test r8, r8
    jz history_done
    sub r8, [rbp+r8+JOURNAL-8]
    lea r10, [rbp+r8+JOURNAL]
    mov r11, [r10+16]
    jmp replay
redo:
    mov r8, [rbp+editor.applied]
    cmp r8, [rbp+editor.history]
    jae history_done
    lea r10, [rbp+r8+JOURNAL]
    add r8, [r10+8]
    add r8, 32
    mov r11, [r10+16]
    xor r11d, 1
replay:
    mov rdi, [r10]
    call seek
    mov rcx, [r10+8]
    test r11d, r11d
    jz .remove
    push r8
    push r10
    mov rdi, rcx
    call reserve_gap
    pop r10
    pop r8
    jc history_done
    lea rsi, [r10+24]
    mov rcx, [r10+8]
    mov rdi, r13
    rep movsb
    mov r13, rdi
    jmp .done
.remove:
    add r14, rcx
.done:
    mov [rbp+editor.applied], r8
    cmp r8, [rbp+editor.saved_history]
    setne byte [rbp+editor.dirty]
history_done:
    ret

; Prompt on row 23, Enter accepts and Ctrl+C cancels. rsi is the prefill.
prompt:
    push rbx
    push rdi
    lea rdi, [rbp+editor.input]
    call copy_string
    dec rdi
    mov r10, rdi
    lea r11, [rbp+editor.input]
    pop rbx
.redraw:
    mov rsi, rbx
    lea rdi, [rbp+editor.label]
    call copy_string
    dec rdi
    mov rsi, r11
    mov rax, r10
    sub rax, rsi
    cmp rax, 48
    jbe .suffix
    lea rsi, [r10-48]
.boundary:
    mov al, [rsi]
    and al, 0xc0
    cmp al, 0x80
    jne .suffix
    inc rsi
    jmp .boundary
.suffix:
    call copy_string
    push rbx
    push r10
    push r11
    mov ebx, 23
    lea rsi, [rbp+editor.label]
    call text_row
    mov edi, [rbp+editor.prompt_col]
    mov esi, 23
    mov eax, USER_SYS_CURSOR
    int 0x80
    pop r11
    pop r10
    pop rbx
    call key
    cmp eax, 3
    je .cancel
    cmp eax, 13
    je .ok
    cmp eax, 10
    je .ok
    cmp eax, 127
    je .back
    cmp eax, 8
    je .back
    mov edx, eax
    cmp eax, 32
    jb .redraw
    cmp eax, 255
    ja .redraw
    lea rdi, [r11+1023]
    lea rax, [rel find_prompt]
    cmp rbx, rax
    jne .limit
    lea rdi, [r11+255]
.limit:
    ; Recover the entered byte after checking the prompt type.
    mov eax, edx
    cmp r10, rdi
    jae .redraw
    mov [r10], al
    inc r10
    jmp .terminate
.back:
    cmp r10, r11
    je .redraw
    dec r10
    mov al, [r10]
    and al, 0xc0
    cmp al, 0x80
    je .back
.terminate:
    mov byte [r10], 0
    jmp .redraw
.cancel:
    stc
    jmp .done
.ok:
    mov rsi, r11
.validate:
    cmp rsi, r10
    jae .valid
    mov rdi, r10
    call decode
    jc .redraw
    add rsi, rcx
    jmp .validate
.valid:
    clc
.done:
    mov byte [rbp+CACHE+23*4096], 0
    pop rbx
    ret

find_text:
    lea rsi, [rbp+editor.query]
    lea rdi, [rel find_prompt]
    call prompt
    jc .done
    lea rsi, [rbp+editor.input]
    lea rdi, [rbp+editor.query]
    call copy_string
    lea rdi, [rbp+editor.query]
    call strlen
    test esi, esi
    jz .done
    mov r11, rsi
    call length
    mov r9, rax
    call position
    mov r10, rax
    xor r8d, r8d
.next:
    inc rax
    cmp rax, r9
    jb .candidate
    xor eax, eax
    inc r8d
.candidate:
    cmp r8d, 1
    ja .miss
    test r8d, r8d
    jz .compare
    cmp rax, r10
    ja .miss
.compare:
    push rax
    xor ecx, ecx
.byte:
    call span
    cmp rsi, rdi
    jae .different
    mov dl, [rbp+rcx+editor.query]
    cmp [rsi], dl
    jne .different
    inc rax
    inc rcx
    cmp rcx, r11
    jb .byte
    pop rdi
    call seek
    test r8d, r8d
    jz .done
    lea rax, [rel wrap_text]
    jmp status
.different:
    pop rax
    jmp .next
.miss:
    lea rax, [rel miss_text]
    jmp status
.done:
    ret

quit:
    cmp byte [rbp+editor.dirty], 0
    je success
    lea rsi, [rel quit_prompt]
    call choice
    or eax, 32
    cmp eax, 'd'
    je success
    cmp eax, 's'
    jne .done
    mov byte [rbp+editor.exit_save], 1
    jmp save
.done:
    ret
choice:
    push rbx
    mov ebx, 23
    call text_row
    call key
    pop rbx
    ret
help:
    lea rsi, [rel help_text]
    call choice
    ret
save:
    lea rsi, [rbp+editor.path]
    lea rdi, [rel save_prompt]
    call prompt
    jc .cancel
    lea rdi, [rbp+editor.input]
    lea rsi, [rbp+editor.path]
.compare:
    lodsb
    scasb
    jne .other
    test al, al
    jnz .compare
    jmp .write
.other:
    lea rdi, [rbp+editor.input]
    call open_path
    cmp rax, -3
    je .write
    test rax, rax
    js .failed
    mov edi, USER_FILE_HANDLE
    mov eax, USER_SYS_CLOSE
    int 0x80
    lea rsi, [rel overwrite]
    call choice
    or eax, 32
    cmp eax, 'y'
    jne .cancel
.write:
    call position
    push rax
    call length
    mov rdi, rax
    call seek
    lea rdi, [rbp+editor.input]
    call strlen
    mov rdx, r12
    mov rcx, r13
    sub rcx, r12
    mov eax, USER_SYS_REPLACE
    int 0x80
    pop rdi
    push rax
    call seek
    pop rax
    test rax, rax
    jnz .failed
    lea rdi, [rbp+editor.path]
    lea rsi, [rbp+editor.input]
    call copy_string
    mov byte [rbp+editor.dirty], 0
    mov byte [rbp+editor.existing], 1
    mov rax, [rbp+editor.applied]
    mov [rbp+editor.saved_history], rax
    cmp byte [rbp+editor.exit_save], 0
    jne success
    lea rax, [rel clean_text]
    jmp status
.failed:
    cmp rax, -2
    je .readonly
    cmp rax, -3
    je .capacity
    lea rax, [rel save_error]
    jmp .message
.readonly:
    lea rax, [rel readonly_text]
    jmp .message
.capacity:
    lea rax, [rel full_text]
.message:
    mov [rbp+editor.status], rax
.cancel:
    mov byte [rbp+editor.exit_save], 0
    ret
status:
    mov [rbp+editor.status], rax
    ret

linebreak: db 13,10
blank: db " ",0
find_prompt: db "Find (^C cancels): ",0
save_prompt: db "Write file (^C cancels): ",0
quit_prompt: db "Unsaved changes: [S]ave  [D]iscard  [C]ancel",0
help_text: db "Arrows Move  Home/End  PgUp/PgDn  Alt+U Undo  Alt+E Redo  Any key: back",0
overwrite: db "Replace existing file? [Y]es / [N]o",0
readonly_text: db "Read-only filesystem. Edits kept.",0
full_text: db "Destination full or file too large. Edits kept.",0
save_error: db "Save failed. Edits kept.",0
wrap_text: db "Search wrapped",0
miss_text: db "Text not found",0
