; Logical offsets. The document always contains complete UTF-8 scalars on
; either side of the gap. A CRLF is one editing unit.
previous:
    test rax, rax
    jz .done
    dec rax
    call span
    cmp byte [rsi], 10
    jne .continuation
    test rax, rax
    jz .done
    dec rax
    call span
    cmp byte [rsi], 13
    je .done
    inc rax
    ret
.continuation:
    mov dl, [rsi]
    and dl, 0xc0
    cmp dl, 0x80
    je previous
.done:
    ret

; Offset rax, column r9. Return byte length ecx, cells edx (-1 for newline).
unit:
    call span
    xor ecx, ecx
    cmp rsi, rdi
    jae .newline
    push rax
    call decode
    cmp eax, 13
    jne .lf
    push rsi
    mov rax, [rsp+8]
    inc rax
    call span
    cmp rsi, rdi
    jae .single_cr
    cmp byte [rsi], 10
    jne .single_cr
    pop rsi
    mov ecx, 2
    jmp .break
.single_cr:
    pop rsi
    mov eax, 13
    jmp .width
.lf:
    cmp eax, 10
    je .break
    cmp eax, 9
    jne .width
    xor edi, edi
    mov edx, r9d
    and edx, 7
    neg edx
    add edx, 8
    pop rax
    ret
.width:
    call display_control
    jc .placeholder
    call cell_width
    xor edi, edi
    mov edx, eax
    pop rax
    ret
.placeholder:
    mov edx, 1
    mov edi, 1
    pop rax
    ret
.break:
    pop rax
.newline:
    mov edx, -1
    ret

; Scan contiguous spans of the gap buffer, including very long lines.
bol:
    test rax, rax
    jz .done
    dec rax
    call span
    mov rcx, rsi
    cmp rsi, r13
    jb .before
    sub rcx, r14
    jmp .scan
.before:
    sub rcx, r12
.scan:
    inc rcx
    mov rdx, rax
    sub rdx, rsi
    mov rdi, rsi
    mov al, 10
    std
    repne scasb
    cld
    lea rax, [rdx+rdi+1]
    jne bol
    inc rax
.done:
    ret

next_line:
    call span
    mov rcx, rdi
    sub rcx, rsi
    jz .done
    mov rdx, rax
    sub rdx, rsi
    mov rdi, rsi
    mov al, 10
    repne scasb
    lea rax, [rdx+rdi]
    jne next_line
.done:
    ret

; Calculate cursor line start and its terminal column.
cursor_line:
    call position
    mov r10, rax
    call bol
    mov r11, rax
    xor r9d, r9d
.next:
    cmp rax, r10
    jae .done
    call unit
    add rax, rcx
    add r9, rdx
    jmp .next
.done:
    ret

draw:
    push rbx
    ; A deletion can bring an old CR and LF together across the gap.
    ; Keep the visible caret on an editing boundary in the resulting text.
    cmp r13, r12
    je .aligned
    cmp r14, [rbp+editor.capacity]
    je .aligned
    cmp byte [r13-1], 13
    jne .aligned
    cmp byte [r14], 10
    jne .aligned
    call position
    lea rdi, [rax-1]
    call seek
.aligned:
    call cursor_line
    mov rax, [rbp+editor.left]
    cmp r9, rax
    jb .shift
    add rax, 77
    cmp r9, rax
    jbe .column
.shift:
    mov rax, r9
    sub rax, 38
    jnc .set_left
    xor eax, eax
.set_left:
    mov [rbp+editor.left], rax
.column:
    sub r9, [rbp+editor.left]
    mov [rbp+editor.cursor_col], r9d
    mov rax, r11
    xor ebx, ebx
    ; After deletions the old viewport offset may now point into a line.
.back:
    cmp rax, [rbp+editor.top]
    jbe .top
    cmp ebx, 20
    je .top
    dec rax
    call bol
    inc ebx
    jmp .back
.top:
    mov [rbp+editor.top], rax
    inc ebx
    mov [rbp+editor.cursor_row], ebx
    xor ebx, ebx
    lea rsi, [rbp+editor.path]
    cmp byte [rbp+editor.dirty], 0
    je .title
    lea rdi, [rbp+editor.title]
    mov ax, '* '
    stosw
    call copy_string
    lea rsi, [rbp+editor.title]
.title:
    call text_row
    mov r10, [rbp+editor.top]
    mov ebx, 1
.rows:
    lea rdi, [rbp+editor.cells]
    mov ecx, 78
    mov al, ' '
    rep stosb
    lea r11, [rbp+ROW]
    xor r9d, r9d
    xor r15d, r15d                 ; Visible cells in this row.
.character:
    mov rax, r10
    call unit
    test ecx, ecx
    jz .row_end
    add r10, rcx
    test edx, edx
    js .row_end
    add r9, rdx
    cmp r9, [rbp+editor.left]
    jb .character
    mov rax, r9
    sub rax, rdx
    cmp rax, [rbp+editor.left]
    jae .visible
    ; A tab or wide glyph can straddle the left edge.
    mov rcx, r9
    sub rcx, [rbp+editor.left]
    add r15d, ecx
    mov rdi, r11
    mov al, ' '
    rep stosb
    mov r11, rdi
    jmp .character
.visible:
    lea eax, [r15+rdx]
    cmp eax, 78
    ja .skip_tail
    test edx, edx
    jz .cells_done
    test edi, edi
    jnz .control
    mov dil, [rsi]
    cmp dil, 9
    je .cells_done
    cmp dil, 126
    jbe .cell
    mov dil, '?'
.cell:
    mov [rbp+r15+editor.cells], dil
.cells_done:
    mov r15d, eax
    lea rax, [rbp+ROW+4096-84]
    cmp r11, rax
    ja .skip_tail
    cmp byte [rsi], 9
    je .spaces
    mov rdi, r11
    rep movsb
    mov r11, rdi
    jmp .character
.control:
    mov byte [rbp+r15+editor.cells], '?'
    mov r15d, eax
    mov byte [r11], '?'
    inc r11
    jmp .character
.spaces:
    mov ecx, edx
    mov rdi, r11
    mov al, ' '
    rep stosb
    mov r11, rdi
    jmp .character
.skip_tail:
    mov rax, r10
    call next_line
    mov r10, rax
.row_end:
    mov ecx, 78
    sub ecx, r15d
    mov rdi, r11
    mov al, ' '
    rep stosb
    mov byte [rdi], 0
    call flush_row
    inc ebx
    cmp ebx, 22
    jb .rows
    mov rsi, [rbp+editor.status]
    test rsi, rsi
    jnz .status
    lea rsi, [rel new_text]
    cmp byte [rbp+editor.existing], 0
    je .dirty
    lea rsi, [rel clean_text]
.dirty:
    cmp byte [rbp+editor.dirty], 0
    je .status
    lea rsi, [rel modified_text]
.status:
    call text_row
    inc ebx
    lea rsi, [rel footer]
    call text_row
    mov edi, [rbp+editor.cursor_col]
    mov esi, [rbp+editor.cursor_row]
    mov eax, USER_SYS_CURSOR
    int 0x80
    pop rbx
    ret

; Labels and prompts share the same two projections as document rows.
text_row:
    push r12
    push r13
    push r14
    push r15
    mov r12, rsi
    mov rdi, rsi
    call strlen
    lea r13, [r12+rsi]
    lea r14, [rbp+ROW]
    xor r15d, r15d
    lea rdi, [rbp+editor.cells]
    mov ecx, 78
    mov al, ' '
    rep stosb
.next:
    cmp r12, r13
    jae .pad
    mov rsi, r12
    mov rdi, r13
    call decode
    jc .invalid
    call display_control
    jc .replace
    call cell_width
    lea edx, [rax+r15]
    cmp edx, 78
    ja .pad
    test eax, eax
    jz .copy
    mov al, [r12]
    cmp al, 127
    jb .cell
    mov al, '?'
.cell:
    mov [rbp+r15+editor.cells], al
.copy:
    mov r15d, edx
    lea rax, [rbp+ROW+4096-84]
    cmp r14, rax
    ja .pad
    mov rsi, r12
    mov rdi, r14
    add r12, rcx
    rep movsb
    mov r14, rdi
    jmp .next
.invalid:
    mov ecx, 1
.replace:
    cmp r15d, 78
    je .pad
    mov byte [rbp+r15+editor.cells], '?'
    mov byte [r14], '?'
    inc r14
    inc r15d
    add r12, rcx
    jmp .next
.pad:
    mov [rbp+editor.prompt_col], r15d
    mov ecx, 78
    sub ecx, r15d
    mov al, ' '
    mov rdi, r14
    rep stosb
    mov byte [rdi], 0
    pop r15
    pop r14
    pop r13
    pop r12
flush_row:
    mov rdi, rbx
    shl rdi, 12
    lea rdi, [rbp+rdi+CACHE]
    lea rsi, [rbp+ROW]
    push rdi
.compare:
    lodsb
    scasb
    jne .change
    test al, al
    jnz .compare
    pop rdi
    ret
.change:
    pop rdi
    lea rsi, [rbp+ROW]
    call copy_string
    lea rdi, [rbp+ROW]
    call strlen
    lea rdx, [rbp+editor.cells]
    mov ecx, ebx
    mov eax, USER_SYS_ROW
    int 0x80
    ret

new_text: db "New file",0
clean_text: db "Saved",0
modified_text: db "Modified",0
footer: db "^G Help   ^O Save   ^X Exit   ^F Find   ^K Cut   ^U Paste",0
