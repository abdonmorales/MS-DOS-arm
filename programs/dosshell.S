// SPDX-License-Identifier: MIT
// DOSSHELL [/T | /G]: a full-screen file manager and program launcher in the
// manner of the DOS Shell. Drive bar, directory tree, file list and a program
// list read from DOSSHELL.INI; files can be viewed, copied, moved, renamed,
// deleted and printed, and every program, batch file or command is run by
// COMMAND itself through E6h. /T draws with ASCII characters, /G with code
// page 437 line characters; by default the latter only on a screen.
//
// Parts: this file (start, keys, main loop, commands), dosshell_scr.inc
// (screen), dosshell_list.inc (drives, tree, files, drawing), dosshell_ui.inc
// (dialogs and menus), dosshell_ops.inc (file operations and the viewer) and
// dosshell_prog.inc (program list and running things).
//
// Kernel access: the shell starts FORMAT, CHKDSK and the like, which need it,
// and a protected program's children are always protected (ABI.md).
.globl __armdos_kernel_access
.set __armdos_kernel_access, 1
.include "lib.inc"

// Global variables are 8-byte slots in .bss; x17 is the address scratch.
.macro ldg reg, sym
    adrp x17, \sym
    ldr \reg, [x17, :lo12:\sym]
.endm
.macro stg reg, sym
    adrp x17, \sym
    str \reg, [x17, :lo12:\sym]
.endm
.macro seti sym, value
    mov x16, #\value
    stg x16, \sym
.endm
.macro var name
    .pushsection .bss
    .balign 8
\name: .skip 8
    .popsection
.endm
.macro buffer name, size
    .pushsection .bss
    .balign 16
\name: .skip \size
    .popsection
.endm
.macro cstr reg, text
    .pushsection .rodata
9877:
    .asciz "\text"
    .popsection
    adrp \reg, 9877b
    add \reg, \reg, :lo12:9877b
.endm

// Keys that are not characters.
.equ K_UP, 0x101
.equ K_DOWN, 0x102
.equ K_RIGHT, 0x103
.equ K_LEFT, 0x104
.equ K_HOME, 0x105
.equ K_END, 0x106
.equ K_INS, 0x107
.equ K_DEL, 0x108
.equ K_PGUP, 0x109
.equ K_PGDN, 0x10a
.equ K_BTAB, 0x10b
.equ K_F1, 0x111            // ... K_F10 = 0x11a
.equ K_F3, 0x113
.equ K_F5, 0x115
.equ K_F7, 0x117
.equ K_F8, 0x118
.equ K_F9, 0x119
.equ K_F10, 0x11a
.equ K_SF9, 0x129
.equ K_ESC, 27
.equ K_ENTER, 13
.equ K_TAB, 9
.equ K_NONE, 0x1ff

.equ F_DRIVES, 0
.equ F_TREE, 1
.equ F_FILES, 2
.equ F_PROGS, 3

.equ V_BOTH, 0
.equ V_FILES, 1
.equ V_PROGS, 2

.equ PATH_MAX, 255
.equ PATHBUF, 264

.include "dosshell_scr.inc"
.include "dosshell_list.inc"
.include "dosshell_ui.inc"
.include "dosshell_ops.inc"
.include "dosshell_prog.inc"

.section .text
// ---------------------------------------------------------------------------
main:
    enter
    mov x19, x0                 // command tail
    mov x20, #0                 // 0 automatic, 1 /T, 2 /G
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    ldrb w2, [x0]
    cbz w2, 3f
    cmp w2, #'/'
    b.ne usage
    ldrb w2, [x0, #2]
    cbnz w2, usage
    ldrb w0, [x0, #1]
    bl toupper
    mov x20, #1
    cmp w0, #'T'
    b.eq 1b
    mov x20, #2
    cmp w0, #'G'
    b.eq 1b
    b usage
3:
    // Both ends must be the console.
    mov x0, #0
    mov x1, #0
    dos 0x44
    cbnz x1, not_console
    tbz x0, #7, not_console
    tst x0, #0x0c               // NUL or CLOCK$
    b.ne not_console
    mov x1, #0x11
    tst x0, x1
    b.eq not_console
    mov x0, #1
    mov x1, #0
    dos 0x44
    cbnz x1, not_console
    tbz x0, #7, not_console
    tst x0, #0x0c
    b.ne not_console
    mov x1, #0x12
    tst x0, x1
    b.eq not_console
    // Line characters on a framebuffer screen, or as asked.
    cmp x20, #1
    b.eq 5f
    cmp x20, #2
    b.eq 4f
    mov x0, #0
    dos 0xe2
    cbnz x1, 5f
    cbz x0, 5f
4:
    seti line_chars, 1
5:
    bl memory_init
    cbnz x0, no_memory
    mov x0, #0x23               // remember COMMAND's Ctrl-C handler
    dos 0x35
    stg x0, old_break
    bl break_install
    seti screen_dirty, 1
    bl programs_load
    bl drives_scan
    bl get_cwd
    bl tree_build
    bl files_load
6:
    ldg x0, quit
    cbnz x0, 7f
    bl render
    bl present
    bl getkey
    bl handle_key
    b 6b
7:
    bl break_restore
    bl screen_reset
    bl memory_free
    mov x0, #0
    leave

usage:
    say "Usage: DOSSHELL [/T | /G]\r\n"
    mov x0, #1
    leave
not_console:
    address x0, redirect_message
    bl eputs
    mov x0, #1
    leave
no_memory:
    address x0, memory_message
    bl eputs
    mov x0, #1
    leave

// Returns x0 = 0 when the tables could be allocated.
memory_init:
    frame
    mov x0, #(MAX_FILES * FE_SIZE)
    dos 0x48
    cbnz x1, 1f
    stg x0, file_table
    mov x0, #POOL_SIZE
    dos 0x48
    cbnz x1, 1f
    stg x0, name_pool
    mov x0, #MAX_NODES
    mov x1, #NODE_SIZE
    mul x0, x0, x1
    dos 0x48
    cbnz x1, 1f
    stg x0, tree_table
    mov x0, #0
    unframe
1:
    bl memory_free
    mov x0, #1
    unframe

memory_free:
    frame
    ldg x0, file_table
    cbz x0, 1f
    dos 0x49
1:
    ldg x0, name_pool
    cbz x0, 2f
    dos 0x49
2:
    ldg x0, tree_table
    cbz x0, 3f
    dos 0x49
3:
    unframe

// ---------------------------------------------------------------------------
// Ctrl-C. The kernel echoes "^C" and calls vector 23h; returning 0 goes on.
// While the shell is waiting for a key nothing else would repaint the screen,
// so the handler does it; otherwise the next present() does.
break_install:
    frame
    mov x0, #0x23
    address x1, break_handler
    dos 0x25
    unframe
break_restore:
    frame
    mov x0, #0x23
    ldg x1, old_break
    dos 0x25
    unframe

break_handler:
    enter
    seti screen_dirty, 1
    ldg x0, in_read
    cbz x0, 1f
    ldg x0, no_paint            // another program's screen
    cbnz x0, 1f
    ldg x0, in_present
    cbnz x0, 1f
    bl present
1:
    mov x0, #0
    leave

// ---------------------------------------------------------------------------
// Keyboard. Returns x0 = a character or K_*.
read_byte:
    frame
    ldg x0, pushed_key
    cbz x0, 1f
    stg xzr, pushed_key
    unframe
1:
    seti in_read, 1
    dos 0x07
    stg xzr, in_read
    and x0, x0, #255
    unframe

// x0 = milliseconds. Returns x0 = 1 when a byte arrived in that time.
input_waits:
    enter
    mrs x19, cntfrq_el0
    mul x19, x19, x0
    mov x20, #1000
    udiv x19, x19, x20
    mrs x20, cntvct_el0
    add x20, x20, x19
1:
    dos 0x0b
    and x0, x0, #255
    cbnz x0, 2f
    isb
    mrs x0, cntvct_el0
    cmp x0, x20
    b.lo 1b
    mov x0, #0
    leave
2:
    mov x0, #1
    leave

getkey:
    enter
    ldg x0, screen_dirty        // a Ctrl-C that arrived while we were busy
    cbz x0, 1f
    bl present
1:
    bl read_byte
    cmp x0, #127
    b.ne 2f
    mov x0, #8
2:
    cmp x0, #K_ESC
    b.ne 9f
    mov x0, #50
    bl input_waits
    cbz x0, escape_key
    bl read_byte
    cmp x0, #'['
    b.eq csi
    cmp x0, #'O'
    b.eq ss3
    stg x0, pushed_key          // Esc, then an ordinary key typed quickly
escape_key:
    mov x0, #K_ESC
9:
    leave
ss3:
    mov x0, #200
    bl input_waits
    cbz x0, unknown_key
    bl read_byte
    sub x1, x0, #'P'
    cmp x1, #3
    b.ls 1f
    cmp x0, #'H'
    b.eq key_home
    cmp x0, #'F'
    b.eq key_end
    sub x1, x0, #'A'
    cmp x1, #3
    b.ls arrow
    b unknown_key
1:
    add x0, x1, #K_F1
    leave
csi:
    mov x19, #0                 // first number
    mov x20, #0                 // second number
    mov x21, #0                 // which one
    mov x22, #0                 // bytes read
1:
    mov x0, #200
    bl input_waits
    cbz x0, unknown_key
    bl read_byte
    add x22, x22, #1
    cmp x22, #32
    b.hi unknown_key
    sub x1, x0, #'0'
    cmp x1, #9
    b.hi 3f
    mov x2, #10
    cbnz x21, 2f
    madd x19, x19, x2, x1
    and x19, x19, #0xfff
    b 1b
2:
    madd x20, x20, x2, x1
    and x20, x20, #0xfff
    b 1b
3:
    cmp x0, #';'
    b.ne 4f
    add x21, x21, #1
    b 1b
4:
    cmp x0, #'@'                // the final byte ends the sequence
    b.lo 1b
    cmp x0, #'~'
    b.eq tilde
    sub x1, x0, #'A'
    cmp x1, #3
    b.ls arrow
    cmp x0, #'H'
    b.eq key_home
    cmp x0, #'F'
    b.eq key_end
    cmp x0, #'Z'
    b.ne unknown_key
    mov x0, #K_BTAB
    leave
arrow:
    add x0, x1, #K_UP
    leave
key_home:
    mov x0, #K_HOME
    leave
key_end:
    mov x0, #K_END
    leave
tilde:
    cmp x19, #20
    b.ne 1f
    cmp x20, #2
    b.ne 1f
    mov x0, #K_SF9
    leave
1:
    cmp x19, #34                // other terminals: ESC[34~ is not used
    b.hs unknown_key
    address x1, tilde_keys
    ldrh w0, [x1, x19, lsl #1]
    cbz w0, unknown_key
    leave
unknown_key:
    mov x0, #K_NONE
    leave

// ---------------------------------------------------------------------------
// x0 = key, in the main screen.
handle_key:
    enter
    mov x19, x0
    cmp x19, #K_F10
    b.ne 1f
    bl menu_run
    cbz x0, 99f
    bl command
    b 99f
1:
    mov x0, #CMD_KEYS
    cmp x19, #K_F1
    b.eq 98f
    mov x0, #CMD_EXIT
    cmp x19, #K_F3
    b.eq 98f
    mov x0, #CMD_REFRESH
    cmp x19, #K_F5
    b.eq 98f
    mov x0, #CMD_PROMPT
    cmp x19, #K_SF9
    b.eq 98f
    cmp x19, #K_TAB
    b.eq 2f
    cmp x19, #K_BTAB
    b.eq 3f
    ldg x20, focus
    cmp x20, #F_DRIVES
    b.eq key_drives
    cmp x20, #F_TREE
    b.eq key_tree
    cmp x20, #F_FILES
    b.eq key_files
    b key_progs
2:
    mov x0, #1
    bl focus_step
    b 99f
3:
    mov x0, #3                  // one back is three forward
    bl focus_step
    b 99f
98:
    bl command
99:
    leave

// x0 = steps: moves the focus round the panes this view has.
focus_step:
    ldg x1, focus
    ldg x2, view
    cmp x2, #V_PROGS
    b.ne 1f
    mov x1, #F_PROGS
    b 4f
1:
    add x1, x1, #1
    and x1, x1, #3
    cmp x2, #V_FILES
    b.ne 2f
    cmp x1, #F_PROGS
    b.eq 1b
2:
    subs x0, x0, #1
    b.ne 1b
4:
    stg x1, focus
    ret

// Drive bar.
key_drives:
    ldg x1, drive_cursor
    ldg x2, drive_count
    cbz x2, 99b
    cmp x19, #K_LEFT
    b.ne 1f
    cbz x1, 99b
    sub x1, x1, #1
    stg x1, drive_cursor
    b 99b
1:
    cmp x19, #K_RIGHT
    b.ne 2f
    add x1, x1, #1
    cmp x1, x2
    b.hs 99b
    stg x1, drive_cursor
    b 99b
2:
    cmp x19, #K_ENTER
    b.ne 3f
    address x3, drive_letters
    ldrb w0, [x3, x1]
    bl drive_switch
    b 99b
3:
    cmp x19, #256
    b.hs 99b
    mov x0, x19
    bl toupper
    address x3, drive_letters
    ldg x2, drive_count
    mov x1, #0
4:
    cmp x1, x2
    b.hs 99b
    ldrb w4, [x3, x1]
    cmp w4, w0
    b.eq 5f
    add x1, x1, #1
    b 4b
5:
    stg x1, drive_cursor
    bl drive_switch
    b 99b

key_tree:
    cmp x19, #'+'
    b.ne 1f
    bl tree_expand_current
    b 99b
1:
    cmp x19, #'-'
    b.ne 2f
    bl tree_collapse_current
    b 99b
2:
    cmp x19, #'*'
    b.ne 3f
    bl tree_expand_branch
    b 99b
3:
    cmp x19, #K_DEL
    b.ne 4f
    bl cmd_delete
    b 99b
4:
    mov x0, x19
    address x1, tree_cur
    ldg x2, tree_count
    ldg x3, pane_height
    ldg x21, tree_cur
    bl list_key
    cbnz x0, 5f
    cmp x19, #33
    b.lo 99b
    cmp x19, #126
    b.hi 99b
    bl tree_jump
5:
    ldg x0, tree_cur
    cmp x0, x21
    b.eq 99b
    bl tree_select
    b 99b

key_files:
    cmp x19, #K_ENTER
    b.ne 1f
    bl cmd_open
    b 99b
1:
    cmp x19, #' '
    b.ne 2f
    bl files_toggle_mark
    b 99b
2:
    cmp x19, #K_DEL
    b.ne 3f
    bl cmd_delete
    b 99b
3:
    cmp x19, #K_F7
    b.ne 4f
    bl cmd_move
    b 99b
4:
    cmp x19, #K_F8
    b.ne 5f
    bl cmd_copy
    b 99b
5:
    cmp x19, #K_F9
    b.ne 6f
    bl cmd_view
    b 99b
6:
    mov x0, x19
    address x1, file_cur
    ldg x2, file_count
    ldg x3, pane_height
    bl list_key
    cbnz x0, 99b
    cmp x19, #33
    b.lo 99b
    cmp x19, #126
    b.hi 99b
    bl files_jump
    b 99b

key_progs:
    cmp x19, #K_ENTER
    b.ne 1f
    bl program_open
    b 99b
1:
    cmp x19, #K_ESC
    b.ne 2f
    bl program_main
    b 99b
2:
    cmp x19, #K_DEL
    b.ne 3f
    bl program_delete
    b 99b
3:
    mov x0, x19
    address x1, prog_cur
    ldg x2, view_count
    ldg x3, prog_height
    bl list_key
    cbnz x0, 99b
    cmp x19, #33
    b.lo 99b
    cmp x19, #126
    b.hi 99b
    bl program_jump
    b 99b

// ---------------------------------------------------------------------------
// x0 = CMD_*: from a menu or a key.
command:
    frame
    cmp x0, #CMD_LAST
    b.hi 1f
    address x1, command_table
    ldrsw x2, [x1, x0, lsl #2]
    add x2, x2, x1
    blr x2
1:
    unframe

cmd_none:
    ret
cmd_exit:
    seti quit, 1
    ret
cmd_view_single:
    seti view, V_FILES
    ldg x0, focus
    cmp x0, #F_PROGS
    b.ne 1f
    seti focus, F_FILES
1:
    ret
cmd_view_both:
    seti view, V_BOTH
    ret
cmd_view_progs:
    seti view, V_PROGS
    seti focus, F_PROGS
    ret

// F5: look at the disk again.
cmd_refresh:
    frame
    bl drives_scan
    bl get_cwd
    bl tree_build
    bl files_reload
    unframe

.section .rodata
redirect_message: .asciz "DOSSHELL needs the screen and keyboard: it cannot be redirected.\r\n"
memory_message: .asciz "Insufficient memory\r\n"
.balign 2
// ESC [ n ~ for n = 0..33.
tilde_keys:
    .hword 0, K_HOME, K_INS, K_DEL, K_END, K_PGUP, K_PGDN, K_HOME, K_END, 0
    .hword 0, K_F1, K_F1 + 1, K_F3, K_F1 + 3, K_F5, 0, K_F1 + 5, K_F7, K_F8
    .hword K_F9, K_F10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0

.equ CMD_OPEN, 1
.equ CMD_RUN, 2
.equ CMD_PRINT, 3
.equ CMD_VIEW, 4
.equ CMD_MOVE, 5
.equ CMD_COPY, 6
.equ CMD_DELETE, 7
.equ CMD_RENAME, 8
.equ CMD_ATTRIB, 9
.equ CMD_MKDIR, 10
.equ CMD_SELALL, 11
.equ CMD_DESEL, 12
.equ CMD_EXIT, 13
.equ CMD_PNEW, 14
.equ CMD_POPEN, 15
.equ CMD_PDELETE, 16
.equ CMD_PPROPS, 17
.equ CMD_CONFIRM, 18
.equ CMD_DISPLAY, 19
.equ CMD_INFO, 20
.equ CMD_VSINGLE, 21
.equ CMD_VBOTH, 22
.equ CMD_VPROGS, 23
.equ CMD_REFRESH, 24
.equ CMD_EXPAND, 25
.equ CMD_BRANCH, 26
.equ CMD_COLLAPSE, 27
.equ CMD_KEYS, 28
.equ CMD_ABOUT, 29
.equ CMD_PROMPT, 30
.equ CMD_LAST, 30
.balign 4
command_table:
    .word cmd_none - command_table
    .word cmd_open - command_table
    .word cmd_run - command_table
    .word cmd_print - command_table
    .word cmd_view - command_table
    .word cmd_move - command_table
    .word cmd_copy - command_table
    .word cmd_delete - command_table
    .word cmd_rename - command_table
    .word cmd_attrib - command_table
    .word cmd_mkdir - command_table
    .word cmd_select_all - command_table
    .word cmd_deselect - command_table
    .word cmd_exit - command_table
    .word program_new - command_table
    .word program_open - command_table
    .word program_delete - command_table
    .word program_properties - command_table
    .word cmd_confirmation - command_table
    .word cmd_display - command_table
    .word cmd_information - command_table
    .word cmd_view_single - command_table
    .word cmd_view_both - command_table
    .word cmd_view_progs - command_table
    .word cmd_refresh - command_table
    .word tree_expand_current - command_table
    .word tree_expand_branch - command_table
    .word tree_collapse_current - command_table
    .word cmd_help_keys - command_table
    .word cmd_about - command_table
    .word command_prompt - command_table

var line_chars
var old_break
var screen_dirty
var in_read
var in_present
var pushed_key
var quit
var focus
var view
