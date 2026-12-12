; Match a built-in or an explicit program path at the start of the draft.
; Return the active bounds in rdi/rsi and completion mode in r15d.
; Profiles are referenced by the command registry, not handler addresses.
complete_file equ completion_operand.file
complete_ls equ completion_operand.directory
complete_directory equ completion_operand.directory
complete_ext_path equ completion_operand.ext_path
complete_two equ completion_operand.two_words
complete_link equ completion_operand.link
complete_truncate equ completion_operand.truncate
complete_range equ completion_operand.range
complete_echo equ completion_operand.echo
complete_partition equ completion_operand.partition
complete_mounts equ completion_operand.mounts
complete_disk equ completion_operand.disk
complete_df equ completion_operand.df
complete_wc equ completion_operand.generic
complete_grep equ completion_operand.grep
complete_time equ completion_operand.time
complete_http equ completion_operand.http
complete_tftp equ completion_operand.tftp
complete_net equ completion_operand.net

completion_operand:
    mov     byte [rel completion_ext_only], 0
    mov     byte [rel completion_quote], 0
    lea     r10, [r12 + r13]
    mov     rdi, r12
    mov     rsi, r12
    xor     edx, edx
    xor     r9d, r9d
.context:
    cmp     rsi, r10
    jae     .context_end
    mov     al, [rsi]
    cmp     al, 0x5C
    jne     .context_quote
    test    edx, edx
    jz      .context_next
    cmp     byte [rsi + 1], '"'
    je      .context_escape
    cmp     byte [rsi + 1], 0x5C
    jne     .context_next
.context_escape:
    inc     rsi
    jmp     .context_next
.context_quote:
    cmp     al, '"'
    jne     .context_operator
    xor     edx, 1
    jmp     .context_next
.context_operator:
    test    edx, edx
    jnz     .context_next
    cmp     al, '&'
    je      .none
    cmp     al, '|'
    jne     .context_output
    lea     rdi, [rsi + 1]
    xor     r9d, r9d
.context_output:
    cmp     al, '>'
    jne     .context_next
    lea     r9, [rsi + 1]
.context_next:
    inc     rsi
    jmp     .context
.context_end:
    test    r9, r9
    jz      .command_start
    mov     rdi, r9
    call    completion_skip_spaces
    mov     r15d, COMPLETE_WORD_PATH
    jmp     .operand_word
.command_start:
    call    completion_skip_spaces
.command:
    mov     r9, rdi
    call    completion_word
    jc      .none
    cmp     r10, rsi
    ja      .lookup
    mov     r15d, COMPLETE_COMMAND
    mov     rax, rdi
.first_path:
    cmp     rax, r10
    jae     .selected
    cmp     byte [rax], '/'
    je      .first_slash
    inc     rax
    jmp     .first_path
.first_slash:
    ; Keep the historical /ver<Tab> shorthand for built-ins.
    cmp     rax, rdi
    jne     .first_explicit
    mov     rax, rdi
    inc     rax
.second_slash:
    cmp     rax, r10
    jae     .slash_command
    cmp     byte [rax], '/'
    je      .first_explicit
    inc     rax
    jmp     .second_slash
.slash_command:
    ; A slash prefix retains built-in aliases only while a name matches.
    lea     rax, [rel commands]
.alias_next:
    mov     rdx, [rax]
    test    rdx, rdx
    jz      .first_explicit
    lea     r8, [rdi + 1]
.alias_byte:
    cmp     r8, r10
    jae     .alias_found
    mov     r9b, [r8]
    cmp     r9b, [rdx]
    jne     .alias_advance
    inc     r8
    inc     rdx
    jmp     .alias_byte
.alias_advance:
    add     rax, COMMAND_SIZE
    jmp     .alias_next
.alias_found:
    inc     rdi

    jmp     .selected
.first_explicit:
    mov     r15d, COMPLETE_WORD_PATH
    jmp     .selected
.lookup:
    push    rsi
    push    r9
    mov     rdi, r9
    call    completion_decode
    lea     rdi, [rel completion_token]
    cmp     byte [rdi], '/'
    jne     .find
    inc     rdi
.find:
    call    shell_command_lookup
    pop     r9
    pop     rsi
    test    rax, rax
    jz      .app
    mov     r11, [rax + 8]
    mov     rax, [rax + 32]
    test    rax, rax
    jz      .none
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     rax
.app:
    ; Recognise shipped apps by basename, with generic paths for other apps.
    lea     rdi, [rel completion_token]
    mov     rax, rdi
.basename:
    cmp     byte [rax], 0
    je      .app_name
    cmp     byte [rax], '/'
    jne     .basename_next
    lea     rdi, [rax + 1]
.basename_next:
    inc     rax
    jmp     .basename
.app_name:
    push    rsi
    push    rdi
    sub     rsp, 8
    lea     rsi, [rel completion_edit]
    call    str_eq
    add     rsp, 8
    pop     rdi
    pop     rsi
    test    eax, eax
    jnz     .edit
    push    rsi
    lea     rsi, [rel completion_hexdump]
    call    str_eq
    pop     rsi
    mov     rdi, rsi
    call    completion_skip_spaces
    test    eax, eax
    jnz     .hexdump
    jmp     .generic
.edit:
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .one_word
.time:
    jmp     .command
.file:
    jmp     .one_word
.generic:
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .generic_active
    cmp     word [rdi], '--'
    jne     .generic_next
    cmp     byte [rdi + 2], ' '
    je      .end_options
.generic_next:
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .generic
.generic_active:
    cmp     byte [rdi], '-'
    je      .none
    mov     r15d, COMPLETE_WORD_PATH
    jmp     .selected
.hexdump:
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .generic_active
    cmp     word [rdi], '-n'
    je      .hex_value
    cmp     word [rdi], '-s'
    jne     .hex_next
.hex_value:
    mov     rdi, rsi
    call    completion_skip_spaces
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .none
.hex_next:
    cmp     word [rdi], '--'
    jne     .hex_option_next
    cmp     byte [rdi + 2], ' '
    je      .end_options
.hex_option_next:
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .hexdump
.end_options:
    mov     rdi, rsi
    call    completion_skip_spaces
.all_paths:
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .all_paths_active
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .all_paths
.all_paths_active:
    mov     r15d, COMPLETE_WORD_PATH
    jmp     .selected
.grep:
    cmp     byte [rdi], '-'
    jne     .pattern
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .none
    cmp     word [rdi], '--'
    je      .end_grep_options
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .grep
.end_grep_options:
    mov     rdi, rsi
    call    completion_skip_spaces
.pattern:
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .none
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .one_word
.net:
    cmp     dword [rdi], 'send'
    jne     .none
    mov     r8d, 3
    jmp     .tftp_skip
.tftp:
    ; get: local is fourth; put: local is third.
    mov     r8d, 3
    cmp     dword [rdi], 'put '
    jne     .tftp_skip
.http:
    mov     r8d, 2
.tftp_skip:
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .none
    mov     rdi, rsi
    call    completion_skip_spaces
    dec     r8d
    jnz     .tftp_skip
    jmp     .one_word

.df:
    cmp     word [rdi], '-h'
    jne     .df_end
    cmp     byte [rdi + 2], ' '
    jne     .one_word
    add     rdi, 2
    call    completion_skip_spaces
.df_end:
    cmp     word [rdi], '--'
    jne     .one_word
    cmp     byte [rdi + 2], ' '
    jne     .one_word
    add     rdi, 2
    call    completion_skip_spaces
    jmp     .one_word

.directory:
    mov     r15d, COMPLETE_DIRECTORY
    jmp     .operand_word
.ext_path:
    mov     byte [rel completion_ext_only], 1
.path:
    mov     r15d, COMPLETE_WORD_PATH
    jmp     .operand_word
.ram:
    mov     r15d, COMPLETE_RAM
    jmp     .raw
.mounts:
    mov     r15d, COMPLETE_MOUNTS
    jmp     .raw
.disk:
    call    completion_plain_word
    cmp     r10, rsi
    jbe     .none
    mov     rax, rsi
    sub     rax, rdi
    cmp     eax, 5
    jne     .repair
    cmp     dword [rdi], 'chec'
    jne     .none
    cmp     byte [rdi + 4], 'k'
    jne     .none
    jmp     .fat_mounts
.repair:
    cmp     eax, 6
    jne     .none
    cmp     dword [rdi], 'repa'
    jne     .none
    cmp     word [rdi + 4], 'ir'
    jne     .none
.fat_mounts:
    mov     rdi, rsi
    call    completion_skip_spaces
    mov     r15d, COMPLETE_FAT_MOUNTS
    jmp     .raw

.link:
    mov     r11d, 1
    mov     byte [rel completion_ext_only], 1
    cmp     word [rdi], '-s'
    jne     .two_words
    cmp     byte [rdi + 2], ' '
    jne     .two_words
    mov     byte [rel completion_ext_only], 0
    add     rdi, 3
.two_words:
    mov     r15d, COMPLETE_WORD_PATH
    call    completion_word
    jc      .none
    cmp     r10, rsi
    jbe     .selected
    ; The second operand of ln must be on ext2, including with -s.
    cmp     r11d, 1
    jne     .second_word
    mov     byte [rel completion_ext_only], 1
.second_word:
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .one_word
.truncate:
    mov     byte [rel completion_ext_only], 1
.one_word:
    mov     r15d, COMPLETE_WORD_PATH
.operand_word:
    call    completion_word
    jc      .none
    jmp     .selected

.range:
    call    completion_skip_number
    jc      .none
    call    completion_skip_number
    jc      .none
    jmp     .path
.echo:
    jmp     .none
.redirect:
    inc     rdi
    cmp     byte [rdi], '>'
    jne     .redirect_path
    inc     rdi
.redirect_path:
    call    completion_skip_spaces
    mov     r15d, COMPLETE_REDIRECT
    jmp     .raw

.partition:
    xor     r9d, r9d
.option:
    call    completion_plain_word
    cmp     byte [rdi], '-'
    jne     .partition_name
    cmp     r10, rsi
    jbe     .none
    lea     rax, [rdi + 2]
    cmp     rsi, rax
    jne     .none
    cmp     word [rdi], '-o'
    je      .ro
    cmp     word [rdi], '-t'
    jne     .none
    bts     r9d, 0
    jc      .none
    call    completion_option_value
    jc      .none
    cmp     eax, 4
    jne     .fat32
    cmp     dword [rdi], 'ext2'
    jne     .none
    jmp     .next_option
.fat32:
    cmp     eax, 5
    jne     .none
    cmp     dword [rdi], 'fat3'
    jne     .none
    cmp     byte [rdi + 4], '2'
    jne     .none
    jmp     .next_option
.ro:
    bts     r9d, 1
    jc      .none
    call    completion_option_value
    jc      .none
    cmp     eax, 2
    jne     .none
    cmp     word [rdi], 'ro'
    jne     .none
.next_option:
    mov     rdi, rsi
    call    completion_skip_spaces
    jmp     .option
.partition_name:
    mov     r15d, COMPLETE_PARTITION
    jmp     .selected

.raw:
    jmp     .operand_word
.selected:
    cmp     r10, rdi
    jb      .none
    cmp     r10, rsi
    ja      .none
    clc
    ret
.none:
    stc
    ret

completion_skip_spaces:
    cmp     byte [rdi], ' '
    jne     .done
    inc     rdi
    jmp     completion_skip_spaces
.done:
    ret

; Find a bare word's end without touching the draft.
completion_plain_word:
    mov     rsi, rdi
.next:
    mov     al, [rsi]
    test    al, al
    jz      .done
    cmp     al, ' '
    je      .done
    cmp     al, '|'
    je      .done
    cmp     al, '>'
    je      .done
    cmp     al, '&'
    je      .done
    inc     rsi
    jmp     .next
.done:
    ret

; Accept an incomplete opening quote while editing, using copy_operand's
; escape rules. A closed quote must be followed by a space or NUL.
completion_word:
    mov     byte [rel completion_quote], 0
    cmp     byte [rdi], '"'
    jne     .plain
    mov     byte [rel completion_quote], 1
    lea     rsi, [rdi + 1]
.quote:
    mov     al, [rsi]
    test    al, al
    jz      .done
    cmp     al, '"'
    je      .close
    cmp     al, 0x5C
    jne     .advance
    cmp     byte [rsi + 1], '"'
    je      .escape
    cmp     byte [rsi + 1], 0x5C
    jne     .advance
.escape:
    inc     rsi
.advance:
    inc     rsi
    jmp     .quote
.close:
    mov     byte [rel completion_quote], 2
    inc     rsi
    cmp     byte [rsi], 0
    je      .done
    cmp     byte [rsi], ' '
    je      .done
    stc
    ret
.plain:
    call    completion_plain_word
.done:
    clc
    ret

completion_option_value:
    mov     rdi, rsi
    call    completion_skip_spaces
    call    completion_plain_word
    cmp     r10, rsi
    jbe     .bad
    mov     rax, rsi
    sub     rax, rdi
    clc
    ret
.bad:
    stc
    ret

completion_skip_number:
    mov     rsi, rdi
.next:
    movzx   eax, byte [rsi]
    sub     eax, '0'
    cmp     eax, 9
    ja      .end
    inc     rsi
    jmp     .next
.end:
    cmp     rsi, rdi
    je      .bad
    cmp     byte [rsi], ' '
    jne     .bad
    mov     rdi, rsi
    call    completion_skip_spaces
    clc
    ret
.bad:
    stc
    ret

; Decode the operand prefix to a separate buffer without modifying the draft.
; Return its decoded length in ecx.
completion_decode:
    xor     ecx, ecx
    lea     rdx, [rel completion_token]
    cmp     byte [rel completion_quote], 0
    je      .copy
    inc     rdi
.copy:
    cmp     rdi, rsi
    jae     .done
    mov     al, [rdi]
    inc     rdi
    cmp     byte [rel completion_quote], 0
    je      .store
    cmp     al, '"'
    je      .done
    cmp     al, 0x5C
    jne     .store
    cmp     rdi, rsi
    jae     .store
    cmp     byte [rdi], '"'
    je      .escape
    cmp     byte [rdi], 0x5C
    jne     .store
.escape:
    mov     al, [rdi]
    inc     rdi
.store:
    mov     [rdx + rcx], al
    inc     ecx
    jmp     .copy
.done:
    mov     byte [rdx + rcx], 0
    ret

section .rodata
completion_edit: db "edit", 0
completion_hexdump: db "hexdump", 0
section .text
