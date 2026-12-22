// SPDX-License-Identifier: MIT
// DOSSHELL: the program list (DOSSHELL.INI), and running things.
// The .INI file is the user's: everything read from it is bounded, and lines
// that do not fit the format are skipped.
.equ MAX_GROUPS, 16
.equ MAX_ITEMS, 128
.equ TEXT_MAX, 128          // titles and commands, with their NUL
.equ ITEM_SIZE, 264         // group, pad, title[128], command[128]
.equ I_GROUP, 0
.equ I_TITLE, 8
.equ I_COMMAND, 136
.equ MAX_ASSOC, 16
.equ ASSOC_SIZE, 136        // extension[8], command[128]
.equ INI_MAX, 32768
.equ INI_LINE, 270

.section .text
// x0 = index. Returns x0 = the item.
item_ptr:
    mov x1, #ITEM_SIZE
    adrp x2, items
    add x2, x2, :lo12:items
    madd x0, x0, x1, x2
    ret

// x0 = index. Returns x0 = the group's title.
group_ptr:
    adrp x1, groups
    add x1, x1, :lo12:groups
    add x0, x1, x0, lsl #7
    ret

// x0 = name. Returns x0 = the group of that title, or -1.
group_find:
    enter
    mov x19, x0
    mov x20, #0
1:
    ldg x0, group_count
    cmp x20, x0
    b.hs 3f
    mov x0, x20
    bl group_ptr
    mov x1, x19
    bl strcmpi
    cbz x0, 2f
    add x20, x20, #1
    b 1b
2:
    mov x0, x20
    leave
3:
    mov x0, #-1
    leave

// x0 = name (1 to 127 characters). Returns x0 = its group, or -1 when there
// is no room.
group_add:
    enter
    mov x19, x0
    bl group_find
    tbz x0, #63, 9f
    ldg x20, group_count
    mov x0, #-1
    cmp x20, #MAX_GROUPS
    b.hs 9f
    mov x0, x20
    bl group_ptr
    mov x1, x0
    mov x0, x19
    bl strcpy
    add x0, x20, #1
    stg x0, group_count
    mov x0, x20
9:
    leave

// x0 = group, x1 = title, x2 = command (both already known to fit).
item_add:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldg x22, item_count
    cmp x22, #MAX_ITEMS
    b.hs 1f
    mov x0, x22
    bl item_ptr
    mov x23, x0
    strb w19, [x23, #I_GROUP]
    mov x0, x20
    add x1, x23, #I_TITLE
    bl strcpy
    mov x0, x21
    add x1, x23, #I_COMMAND
    bl strcpy
    add x22, x22, #1
    stg x22, item_count
1:
    leave

// The built-in list.
programs_default:
    enter
    stg xzr, item_count
    stg xzr, group_count
    cstr x0, "Main"
    bl group_add
    cstr x0, "Disk Utilities"
    bl group_add
    address x19, default_items
    bl editor_exists
    mov x22, x0
1:
    ldrb w20, [x19], #1
    cmp w20, #255
    b.eq 3f
    mov x21, x19                // title
    mov x0, x19
    bl past_string
    mov x19, x0                 // command
    mov x2, x19
    cbz x22, 2f
    mov x0, x19
    cstr x1, "EDLIN %1"
    bl strcmp
    cmp x0, #0
    mov x2, x19
    b.ne 2f
    cstr x2, "EDIT %1"
2:
    mov x0, x20
    mov x1, x21
    bl item_add
    mov x0, x19
    bl past_string
    mov x19, x0
    b 1b
3:
    leave

// Returns x0 = 1 when EDIT.EXE is in the boot drive's root or on the PATH.
editor_exists:
    enter
    mov x0, #5
    dos 0x33
    add w2, w2, #('A' - 1)
    address x0, ini_temp
    strb w2, [x0]
    mov w1, #':'
    strb w1, [x0, #1]
    mov w1, #'\\'
    strb w1, [x0, #2]
    strb wzr, [x0, #3]
    cstr x1, "EDIT.EXE"
    address x2, scratch_path
    bl join_checked
    address x0, scratch_path
    mov x1, #0
    dos 0x43
    cbz x1, 7f
    cstr x0, "PATH"
    bl getenv
    cbz x0, 8f
    mov x19, x0
1:
    ldrb w0, [x19]
    cbz w0, 8f
    address x20, ini_temp
    mov x21, #0
2:
    ldrb w0, [x19]
    cbz w0, 3f
    add x19, x19, #1
    cmp w0, #';'
    b.eq 3f
    cmp x21, #PATH_MAX - 16
    b.hs 2b
    strb w0, [x20, x21]
    add x21, x21, #1
    b 2b
3:
    strb wzr, [x20, x21]
    cbz x21, 1b
    mov x0, x20
    cstr x1, "EDIT.EXE"
    address x2, scratch_path
    bl join_checked
    cbnz x0, 1b
    address x0, scratch_path
    mov x1, #0
    dos 0x43
    cbnz x1, 1b
7:
    mov x0, #1
    leave
8:
    mov x0, #0
    leave

// ini_path = DOSSHELL.INI in %DOSSHELL%, else in the boot drive's root.
ini_locate:
    enter
    cstr x0, "DOSSHELL"
    bl getenv
    cbz x0, 1f
    ldrb w1, [x0]
    cbz w1, 1f
    mov x19, x0
    cstr x1, "DOSSHELL.INI"
    address x2, ini_path
    bl join_checked
    cbz x0, 9f
1:
    mov x0, #5
    dos 0x33
    add w2, w2, #('A' - 1)
    address x0, ini_path
    strb w2, [x0], #1
    cstr x1, ":\\DOSSHELL.INI"
    bl append
9:
    leave

programs_load:
    enter
    seti opt_confirm_delete, 1
    seti opt_confirm_replace, 1
    stg xzr, item_count
    stg xzr, group_count
    stg xzr, assoc_count
    stg xzr, program_group
    cstr x0, "Main"
    bl group_add
    bl ini_locate
    address x0, ini_path
    mov x1, #0
    dos 0x3d
    cbnz x1, 7f
    mov x19, x0
    mov x20, #0                 // bytes
    address x21, ini_buffer
1:
    mov x0, x19
    add x1, x21, x20
    mov x2, #INI_MAX
    sub x2, x2, x20
    cbz x2, 2f
    dos 0x3f
    cbnz x1, 2f
    cbz x0, 2f
    add x20, x20, x0
    b 1b
2:
    mov x0, x19
    dos 0x3e
    cmp x20, #INI_MAX           // a longer file loses its last, cut line
    b.lo 4f
3:
    cbz x20, 4f
    sub x20, x20, #1
    ldrb w0, [x21, x20]
    cmp w0, #10
    b.ne 3b
4:
    mov x0, x21
    mov x1, x20
    bl ini_parse
7:
    ldg x0, item_count
    cbnz x0, 9f
    bl programs_default
9:
    leave

// x0 = text, x1 = length.
ini_parse:
    enter
    mov x19, x0
    add x20, x0, x1             // end
    stg xzr, ini_section
    stg xzr, ini_group
    stg xzr, ini_started
1:
    cmp x19, x20
    b.hs 9f
    address x21, ini_line
    mov x22, #0                 // length
    mov x23, #0                 // bad
2:
    cmp x19, x20
    b.hs 3f
    ldrb w0, [x19], #1
    cmp w0, #10
    b.eq 3f
    cmp w0, #13
    b.eq 2b
    cmp w0, #9
    b.eq 21f
    cmp w0, #32
    b.hs 21f
    mov x23, #1
21:
    cmp x22, #INI_LINE - 1
    b.hs 22f
    strb w0, [x21, x22]
    add x22, x22, #1
    b 2b
22:
    mov x23, #1
    b 2b
3:
    strb wzr, [x21, x22]
    cbnz x23, 1b
    mov x0, x21
    bl rtrim
    mov x0, x21
    bl skip_blanks
    bl ini_one_line
    b 1b
9:
    leave

// x0 = a line, trimmed; it may be changed.
ini_one_line:
    enter
    mov x19, x0
    ldrb w0, [x19]
    cbz w0, 9f
    cmp w0, #';'
    b.eq 9f
    cmp w0, #'['
    b.ne 5f
    mov x0, x19
    bl strlen
    sub x20, x0, #1
    ldrb w1, [x19, x20]
    cmp w1, #']'
    b.ne 9f
    strb wzr, [x19, x20]
    add x19, x19, #1
    sub x20, x20, #1            // name length
    seti ini_section, -1
    cbz x20, 9f
    cmp x20, #TEXT_MAX - 1
    b.hi 9f
    mov x0, x19
    cstr x1, "-Associations"
    bl strcmpi
    cbnz x0, 1f
    seti ini_section, 1
    b 9f
1:
    mov x0, x19
    cstr x1, "-Settings"
    bl strcmpi
    cbnz x0, 2f
    seti ini_section, 2
    b 9f
2:
    ldg x0, ini_started
    seti ini_started, 1
    cbnz x0, 3f
    stg xzr, ini_group          // the first section is the main group
    stg xzr, ini_section
    b 9f
3:
    mov x0, x19
    bl group_add
    tbnz x0, #63, 9f
    stg x0, ini_group
    stg xzr, ini_section
    b 9f
5:
    mov x20, x19                // find the '='
6:
    ldrb w0, [x20]
    cbz w0, 9f
    cmp w0, #'='
    b.eq 7f
    add x20, x20, #1
    b 6b
7:
    strb wzr, [x20], #1
    mov x0, x19
    bl rtrim
    mov x0, x20
    bl skip_blanks
    mov x20, x0
    mov x0, x19
    bl strlen
    mov x21, x0                 // key length
    mov x0, x20
    bl strlen
    mov x22, x0                 // value length
    cbz x21, 9f
    cbz x22, 9f
    cmp x21, #TEXT_MAX - 1
    b.hi 9f
    cmp x22, #TEXT_MAX - 1
    b.hi 9f
    ldg x23, ini_section
    cbnz x23, 8f
    seti ini_started, 1
    ldg x0, ini_group
    mov x1, x19
    mov x2, x20
    bl item_add
    b 9f
8:
    cmp x23, #1
    b.ne 85f
    cmp x21, #7
    b.hi 9f
    ldg x23, assoc_count
    cmp x23, #MAX_ASSOC
    b.hs 9f
    mov x1, #ASSOC_SIZE
    address x2, assocs
    madd x24, x23, x1, x2
    mov x0, x19
    mov x1, x24
    bl strcpy
    mov x0, x20
    add x1, x24, #8
    bl strcpy
    add x23, x23, #1
    stg x23, assoc_count
    b 9f
85:
    cmp x23, #2
    b.ne 9f
    ldrb w23, [x20]             // one digit
    sub w23, w23, #'0'
    cmp w23, #9
    b.hi 9f
    mov x0, x19
    cstr x1, "ConfirmDelete"
    bl strcmpi
    cbnz x0, 86f
    cmp w23, #1
    b.hi 9f
    stg x23, opt_confirm_delete
    b 9f
86:
    mov x0, x19
    cstr x1, "ConfirmReplace"
    bl strcmpi
    cbnz x0, 87f
    cmp w23, #1
    b.hi 9f
    stg x23, opt_confirm_replace
    b 9f
87:
    mov x0, x19
    cstr x1, "Hidden"
    bl strcmpi
    cbnz x0, 88f
    cmp w23, #1
    b.hi 9f
    stg x23, opt_hidden
    b 9f
88:
    mov x0, x19
    cstr x1, "Sort"
    bl strcmpi
    cbnz x0, 9f
    cmp w23, #4
    b.hi 9f
    stg x23, opt_sort
9:
    leave

// x0 = extension. Returns x0 = the command that opens such files, or 0 to
// view them.
association:
    enter
    mov x19, x0
    mov x20, #0
1:
    ldg x0, assoc_count
    cmp x20, x0
    b.hs 3f
    mov x1, #ASSOC_SIZE
    address x2, assocs
    madd x21, x20, x1, x2
    mov x0, x21
    mov x1, x19
    bl strcmpi
    cbnz x0, 2f
    add x20, x21, #8
    b 5f
2:
    add x20, x20, #1
    b 1b
3:
    address x21, default_assocs
4:
    ldrb w0, [x21]
    cbz w0, 8f
    mov x0, x21
    mov x1, x19
    bl strcmpi
    cbnz x0, 41f
    mov x0, x21
    bl past_string
    mov x20, x0
    b 5f
41:
    mov x0, x21
    bl past_string
    bl past_string
    mov x21, x0
    b 4b
5:
    mov x0, x20
    cstr x1, "EDIT"
    bl strcmpi
    cbnz x0, 6f
    bl editor_exists
    cbz x0, 8f
6:
    mov x0, x20
    leave
8:
    mov x0, #0
    leave

// ---------------------------------------------------------------------------
// Saving: a temporary file beside DOSSHELL.INI, then renamed over it; the
// previous one is kept as DOSSHELL.BAK.
// x0 = string: adds it to the file being written.
save_text:
    enter
    mov x19, x0
    ldg x0, save_error
    cbnz x0, 9f
    mov x0, x19
    bl strlen
    mov x20, x0
    cbz x20, 9f
    ldg x0, save_handle
    mov x1, x19
    mov x2, x20
    dos 0x40
    cbnz x1, 8f
    cmp x0, x20
    b.eq 9f
    mov x0, #39
8:
    stg x0, save_error
9:
    leave

save_line:
    frame
    bl save_text
    cstr x0, "\r\n"
    bl save_text
    unframe

// x0 = key, x1 = value.
save_pair:
    enter
    mov x19, x1
    bl save_text
    cstr x0, "="
    bl save_text
    mov x0, x19
    bl save_line
    leave

// x0 = key, x1 = a small number.
save_setting:
    enter
    mov x19, x0
    address x0, setting_text
    bl append_number
    mov x0, x19
    address x1, setting_text
    bl save_pair
    leave

programs_save:
    enter
    stg xzr, save_error
    address x0, ini_path
    bl temporary_path
    cbnz x0, 8f
    address x0, temp_path
    mov x1, #0
    dos 0x5a
    cbnz x1, 8f
    stg x0, save_handle
    cstr x0, "; DOSSHELL program list"
    bl save_line
    mov x19, #0                 // group
1:
    ldg x0, group_count
    cmp x19, x0
    b.hs 4f
    cstr x0, "["
    bl save_text
    mov x0, x19
    bl group_ptr
    bl save_text
    cstr x0, "]"
    bl save_line
    mov x20, #0
2:
    ldg x0, item_count
    cmp x20, x0
    b.hs 3f
    mov x0, x20
    bl item_ptr
    mov x21, x0
    ldrb w1, [x21, #I_GROUP]
    cmp x1, x19
    b.ne 21f
    add x0, x21, #I_TITLE
    add x1, x21, #I_COMMAND
    bl save_pair
21:
    add x20, x20, #1
    b 2b
3:
    add x19, x19, #1
    b 1b
4:
    cstr x0, "[-Associations]"
    bl save_line
    mov x19, #0
5:
    ldg x0, assoc_count
    cmp x19, x0
    b.hs 6f
    mov x1, #ASSOC_SIZE
    address x2, assocs
    madd x0, x19, x1, x2
    add x1, x0, #8
    bl save_pair
    add x19, x19, #1
    b 5b
6:
    cstr x0, "[-Settings]"
    bl save_line
    cstr x0, "ConfirmDelete"
    ldg x1, opt_confirm_delete
    bl save_setting
    cstr x0, "ConfirmReplace"
    ldg x1, opt_confirm_replace
    bl save_setting
    cstr x0, "Hidden"
    ldg x1, opt_hidden
    bl save_setting
    cstr x0, "Sort"
    ldg x1, opt_sort
    bl save_setting
    ldg x0, save_handle
    dos 0x3e
    cbz x1, 61f
    stg x0, save_error
61:
    ldg x0, save_error
    cbnz x0, 7f
    // DOSSHELL.INI -> DOSSHELL.BAK, the temporary -> DOSSHELL.INI
    address x0, ini_path
    address x1, bak_path
    bl strcpy
    cstr x1, "BAK"
    sub x0, x0, #3
    bl append
    address x0, bak_path
    dos 0x41
    address x0, ini_path
    address x1, bak_path
    dos 0x56
    cbz x1, 62f
    cmp x0, #2
    b.ne 7f
62:
    address x0, temp_path
    address x1, ini_path
    dos 0x56
    cbz x1, 9f
    mov x20, x0                 // put the old list back
    address x0, bak_path
    address x1, ini_path
    dos 0x56
    mov x0, x20
7:
    mov x19, x0
    address x0, temp_path
    dos 0x41
    mov x0, x19
8:
    address x1, ini_path
    bl show_error               // the change stays until the shell ends
9:
    leave

// ---------------------------------------------------------------------------
// The list on the screen: the group's items, led by "Main" in other groups.
program_view_build:
    enter
    mov x19, #0                 // entries
    address x20, view_items
    ldg x21, program_group
    cbz x21, 1f
    mov w0, #-1
    strh w0, [x20]
    mov x19, #1
1:
    mov x22, #0
2:
    ldg x0, item_count
    cmp x22, x0
    b.hs 4f
    mov x0, x22
    bl item_ptr
    ldrb w1, [x0, #I_GROUP]
    cmp x1, x21
    b.ne 3f
    strh w22, [x20, x19, lsl #1]
    add x19, x19, #1
3:
    add x22, x22, #1
    b 2b
4:
    stg x19, view_count
    leave

// x0 = position. Returns x0 = the item there, or -1 for "Main".
program_at:
    address x1, view_items
    ldrsh x0, [x1, x0, lsl #1]
    ret

program_view_title:
    frame
    bl program_at
    tbnz x0, #63, 1f
    bl item_ptr
    add x0, x0, #I_TITLE
    unframe
1:
    cstr x0, "Main"
    unframe

program_group_title:
    frame
    ldg x0, program_group
    bl group_ptr
    unframe

// Returns x0 = the item under the bar, or -1.
program_current:
    frame
    bl program_view_build
    ldg x0, view_count
    ldg x1, prog_cur
    cmp x1, x0
    b.hs 1f
    mov x0, x1
    bl program_at
    unframe
1:
    mov x0, #-1
    unframe

program_main:
    ldg x0, program_group
    cbz x0, 1f
    stg xzr, program_group
    stg xzr, prog_top
    ldg x0, main_cursor
    stg x0, prog_cur
1:
    ret

// x19 = the letter typed.
program_jump:
    enter
    mov x0, x19
    bl toupper
    mov x19, x0
    bl program_view_build
    ldg x20, prog_cur
    ldg x21, view_count
    mov x22, #1
1:
    cmp x22, x21
    b.hi 3f
    add x0, x20, x22
    udiv x1, x0, x21
    msub x23, x1, x21, x0
    mov x0, x23
    bl program_view_title
    ldrb w0, [x0]
    bl toupper
    cmp w0, w19
    b.eq 2f
    add x22, x22, #1
    b 1b
2:
    stg x23, prog_cur
3:
    leave

program_open:
    enter
    bl program_view_build
    ldg x0, view_count
    cbz x0, 9f
    bl program_current
    tbz x0, #63, 1f
    bl program_main
    b 9f
1:
    bl item_ptr
    mov x19, x0
    add x20, x19, #I_COMMAND
    ldrb w0, [x20]
    cmp w0, #'['
    b.ne 3f
    // A group: its title between the brackets.
    add x0, x20, #1
    address x1, component
    bl strcpy
    address x1, component
    cmp x0, x1
    b.eq 2f
    ldurb w2, [x0, #-1]
    cmp w2, #']'
    b.ne 2f
    sturb wzr, [x0, #-1]
    address x0, component
    bl group_find
    tbnz x0, #63, 2f
    ldg x1, program_group
    ldg x2, prog_cur
    cbnz x1, 11f
    stg x2, main_cursor
11:
    stg x0, program_group
    stg xzr, prog_cur
    stg xzr, prog_top
    b 9f
2:
    cstr x0, "There is no such program group."
    bl show_notice
    b 9f
3:
    mov x0, x20
    cstr x1, "COMMAND"
    bl strcmpi
    cbnz x0, 4f
    bl command_prompt
    b 9f
4:
    // Put the parameters where the command has %1.
    mov x0, x20
    cstr x1, "%1"
    mov x2, #0
    bl strstr
    cbz x0, 7f
    address x21, parameter_field
    strb wzr, [x21]
    add x0, x19, #I_TITLE
    mov x1, x20
    cstr x2, "Parameters:"
    mov x3, x21
    mov x4, #TEXT_MAX - 1
    bl input_box
    cbz x0, 9f
    address x22, cmd_line
    mov x23, #0                 // length
    mov x24, x20                // command
5:
    ldrb w0, [x24]
    cbz w0, 6f
    cmp w0, #'%'
    b.ne 55f
    ldrb w1, [x24, #1]
    cmp w1, #'1'
    b.ne 55f
    add x24, x24, #2
    mov x25, x21
51:
    ldrb w0, [x25], #1
    cbz w0, 5b
    cmp x23, #PATH_MAX
    b.hs 58f
    strb w0, [x22, x23]
    add x23, x23, #1
    b 51b
55:
    add x24, x24, #1
    cmp x23, #PATH_MAX
    b.hs 58f
    strb w0, [x22, x23]
    add x23, x23, #1
    b 5b
58:
    cstr x0, "The command line would be too long."
    bl show_notice
    b 9f
6:
    strb wzr, [x22, x23]
    mov x0, x22
    bl run_line
    b 9f
7:
    mov x0, x20
    bl run_line
9:
    leave

// The two fields of New and Properties. x0 = title. Returns x0 = 1 with a
// usable title and command in title_field and command_field.
program_form:
    enter
    bl form_begin
    address x19, title_field
    address x20, command_field
    mov x0, #FT_FIELD
    cstr x1, "Title:"
    mov x2, x19
    mov x3, #TEXT_MAX - 1
    bl form_add
    mov x0, #FT_FIELD
    cstr x1, "Command:"
    mov x2, x20
    mov x3, #TEXT_MAX - 1
    bl form_add
    bl form_run
    cbz x0, 9f
    mov x0, x19
    bl trim_field
    mov x0, x20
    bl trim_field
    ldrb w0, [x20]
    cbz w0, 8f
    ldrb w0, [x19]
    cbz w0, 8f
    cmp w0, #'['                // these would not read back from the file
    b.eq 8f
    cmp w0, #';'
    b.eq 8f
    mov x0, x19
    mov x1, #'='
    bl string_has
    cbnz x0, 8f
    mov x0, #1
    leave
8:
    cstr x0, "Both are needed; a title has no '=' and starts with no '[' or ';'."
    bl show_notice
    mov x0, #0
9:
    leave

// A command "[Name]" opens the group Name, made if need be. Returns x0 = 0
// when it cannot be.
program_group_for:
    enter
    address x19, command_field
    ldrb w0, [x19]
    cmp w0, #'['
    b.ne 8f
    add x0, x19, #1
    address x1, component
    bl strcpy
    address x1, component
    cmp x0, x1
    b.eq 7f
    ldurb w2, [x0, #-1]
    cmp w2, #']'
    b.ne 7f
    sturb wzr, [x0, #-1]
    ldrb w0, [x1]
    cbz w0, 7f
    cmp w0, #'-'
    b.eq 7f
    mov x0, x1
    bl group_add
    tbz x0, #63, 8f
    cstr x0, "There is no room for another group."
    bl show_notice
    mov x0, #0
    leave
7:
    cstr x0, "A group is given as [Name]."
    bl show_notice
    mov x0, #0
    leave
8:
    mov x0, #1
    leave

program_new:
    enter
    ldg x0, item_count
    cmp x0, #MAX_ITEMS
    b.hs 8f
    address x0, title_field
    strb wzr, [x0]
    address x0, command_field
    strb wzr, [x0]
    cstr x0, "New Program"
    bl program_form
    cbz x0, 9f
    bl program_group_for
    cbz x0, 9f
    ldg x0, program_group
    address x1, title_field
    address x2, command_field
    bl item_add
    bl programs_save
    b 9f
8:
    cstr x0, "The program list is full."
    bl show_notice
9:
    leave

program_properties:
    enter
    bl program_current
    tbnz x0, #63, 9f
    bl item_ptr
    mov x19, x0
    add x0, x19, #I_TITLE
    address x1, title_field
    bl strcpy
    add x0, x19, #I_COMMAND
    address x1, command_field
    bl strcpy
    cstr x0, "Program Properties"
    bl program_form
    cbz x0, 9f
    bl program_group_for
    cbz x0, 9f
    address x0, title_field
    add x1, x19, #I_TITLE
    bl strcpy
    address x0, command_field
    add x1, x19, #I_COMMAND
    bl strcpy
    bl programs_save
9:
    leave

program_delete:
    enter
    bl program_current
    tbnz x0, #63, 9f
    mov x19, x0
    bl item_ptr
    mov x20, x0
    cstr x0, "Delete Program"
    add x1, x20, #I_TITLE
    cstr x2, "Remove this entry from the list?"
    mov x3, #1
    bl message_box
    cbz x0, 9f
    ldg x2, item_count
    sub x2, x2, #1
    stg x2, item_count
    sub x2, x2, x19
    mov x3, #ITEM_SIZE
    mul x2, x2, x3
    mov x0, x20
    add x1, x20, #ITEM_SIZE
    bl move_memory
    bl programs_save
9:
    leave

// ---------------------------------------------------------------------------
// Waits for one key of the console without touching the screen.
wait_key:
    frame
    bl read_byte
    cmp x0, #K_ESC
    b.ne 2f
1:
    mov x0, #50                 // the rest of a key's sequence
    bl input_waits
    cbz x0, 2f
    bl read_byte
    b 1b
2:
    unframe

// x0 = the line, at most 255 characters. COMMAND runs it with its own Ctrl-C
// handler in place. Returns x0 = error code or 0, x1 = 1 if it was EXIT.
command_run:
    enter
    mov x19, x0
    bl break_restore
    mov x0, x19
    dos 0xe6
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl break_install
    mov x0, #0
    cmp x20, #0
    csel x0, x19, x0, ne
    mov x1, #0
    csel x1, x21, x1, eq
    leave

// What may have changed while something else ran.
after_child:
    frame
    stg xzr, no_paint
    seti screen_dirty, 1
    bl drives_scan
    bl get_cwd
    bl tree_build
    bl files_reload
    unframe

// x0 = a command line.
run_line:
    enter
    mov x19, x0
    bl strlen
    cmp x0, #PATH_MAX
    b.hi 8f
    mov x0, x19
    address x1, run_buffer
    bl strcpy
    bl screen_reset
    seti no_paint, 1
    address x0, run_buffer
    bl command_run
    mov x19, x0
    cbnz x19, 1f
    cstr x0, "\r\nPress any key to return to ARM DOS Shell"
    bl puts
    bl wait_key
1:
    bl after_child
    cbz x19, 9f
    mov x0, x19
    address x1, run_buffer
    bl show_error
    leave
8:
    cstr x0, "The command line is too long."
    bl show_notice
9:
    leave

command_prompt:
    enter
    bl screen_reset
    seti no_paint, 1
    cstr x0, "Type EXIT to return to ARM DOS Shell\r\n"
    bl puts
1:
    bl get_cwd
    cstr x0, "\r\n"
    bl puts
    address x0, cwd
    bl puts
    cstr x0, ">"
    bl puts
    address x0, prompt_line
    mov w1, #255                // 254 characters and the CR
    strb w1, [x0]
    bl read_console_line
    mov x19, x0
    bl skip_blanks
    ldrb w0, [x0]
    cbz w0, 1b
    mov x0, x19
    bl command_run
    mov x20, x1
    cbz x0, 2f
    mov x1, x19
    bl print_error
2:
    cbz x20, 1b
    bl after_child
    leave

.section .rodata
.macro program group, title, command
    .byte \group
    .asciz "\title"
    .asciz "\command"
.endm
default_items:
    program 0, "Command Prompt", "COMMAND"
    program 0, "Editor", "EDLIN %1"
    program 0, "ARM BASIC", "BASIC"
    program 0, "Memory Usage", "MEM"
    program 0, "Drive Map", "TREE \\"
    program 0, "Disk Utilities", "[Disk Utilities]"
    program 1, "Disk Copy", "DISKCOPY %1"
    program 1, "Format", "FORMAT %1"
    program 1, "Disk Compare", "DISKCOMP %1"
    program 1, "Check Disk", "CHKDSK %1"
    program 1, "Backup", "BACKUP %1"
    program 1, "Restore", "RESTORE %1"
    program 1, "Disk Label", "LABEL %1"
    program 1, "Recover Files", "RECOVER %1"
    program 1, "Copy System Files", "SYS %1"
    .byte 255
default_assocs:
    .asciz "BAS"
    .asciz "BASIC"
    .asciz "TXT"
    .asciz "EDIT"
    .asciz "INI"
    .asciz "EDIT"
    .byte 0

buffer groups, MAX_GROUPS * TEXT_MAX
buffer items, MAX_ITEMS * ITEM_SIZE
buffer assocs, MAX_ASSOC * ASSOC_SIZE
buffer view_items, (MAX_ITEMS + 1) * 2
buffer ini_path, PATHBUF
buffer bak_path, PATHBUF
buffer ini_temp, PATHBUF
buffer ini_line, INI_LINE
buffer ini_buffer, INI_MAX + 8
buffer setting_text, 24
buffer title_field, PATHBUF
buffer command_field, PATHBUF
buffer parameter_field, PATHBUF
buffer run_buffer, PATHBUF
buffer prompt_line, 260
var group_count
var item_count
var assoc_count
var program_group
var main_cursor
var view_count
var prog_cur
var prog_top
var ini_section
var ini_group
var ini_started
var save_handle
var save_error
var no_paint
var opt_confirm_delete
var opt_confirm_replace
.section .text
