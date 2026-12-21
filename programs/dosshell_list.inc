// SPDX-License-Identifier: MIT
// DOSSHELL: drives, the directory tree, the file list and the main screen.
.equ MAX_FILES, 4096
.equ FE_SIZE, 32            // file entry: size, name offset, date, time, ...
.equ FE_BYTES, 0
.equ FE_NAME, 8
.equ FE_DATE, 12
.equ FE_TIME, 14
.equ FE_ATTR, 16
.equ FE_MARK, 17
.equ FE_SEQ, 20
.equ POOL_SIZE, 524288
.equ MAX_NODES, 2048
.equ NODE_SIZE, 264         // tree node: depth, flags, pad, name[260]
.equ N_DEPTH, 0
.equ N_FLAGS, 1
.equ N_NAME, 4
.equ NF_SUB, 1              // has subdirectories
.equ NF_OPEN, 2             // they are shown
.equ MAX_DEPTH, 128
.equ DTA_ATTR, 0
.equ DTA_SIZE, 8
.equ DTA_TIME, 16
.equ DTA_DATE, 18
.equ DTA_NAME, 24

.section .text
// The one search buffer.
set_dta:
    frame
    address x0, dta
    mov x1, #280
    dos 0x1a
    unframe

// ---------------------------------------------------------------------------
// List movement. x0 = key, x1 = address of the cursor, x2 = count, x3 = page.
// Returns x0 = 1 when the key moves a cursor.
list_key:
    ldr x4, [x1]
    cmp x0, #K_UP
    b.ne 1f
    sub x4, x4, #1
    b 7f
1:
    cmp x0, #K_DOWN
    b.ne 2f
    add x4, x4, #1
    b 7f
2:
    cmp x0, #K_PGUP
    b.ne 3f
    sub x4, x4, x3
    b 7f
3:
    cmp x0, #K_PGDN
    b.ne 4f
    add x4, x4, x3
    b 7f
4:
    cmp x0, #K_HOME
    b.ne 5f
    mov x4, #0
    b 7f
5:
    cmp x0, #K_END
    b.ne 6f
    mov x4, x2
    b 7f
6:
    mov x0, #0
    ret
7:
    sub x5, x2, #1
    cmp x4, x5
    csel x4, x5, x4, gt
    cmp x4, #0
    csel x4, xzr, x4, lt
    str x4, [x1]
    mov x0, #1
    ret

// x0 = address of cursor, x1 = address of top, x2 = count, x3 = height:
// keeps the cursor in the list and on the screen.
list_fix:
    ldr x4, [x0]
    ldr x5, [x1]
    sub x6, x2, #1
    cmp x4, x6
    csel x4, x6, x4, gt
    cmp x4, #0
    csel x4, xzr, x4, lt
    sub x6, x2, x3              // the last useful top
    cmp x5, x6
    csel x5, x6, x5, gt
    cmp x5, #0
    csel x5, xzr, x5, lt
    cmp x4, x5
    csel x5, x4, x5, lt
    add x6, x5, x3
    cmp x4, x6
    b.lt 1f
    sub x5, x4, x3
    add x5, x5, #1
1:
    str x4, [x0]
    str x5, [x1]
    ret

// ---------------------------------------------------------------------------
// Drives: every letter that IOCTL 44h/08h knows.
drives_scan:
    enter
    mov x19, #1
    mov x20, #0
1:
    mov x0, x19
    mov x1, #8
    dos 0x44
    cbnz x1, 2f
    address x2, drive_letters
    add w3, w19, #('A' - 1)
    strb w3, [x2, x20]
    add x20, x20, #1
2:
    add x19, x19, #1
    cmp x19, #26
    b.ls 1b
    stg x20, drive_count
    leave

// cwd = "X:\PATH" of the current drive; the drive bar follows it.
get_cwd:
    enter
    dos 0x19
    and x19, x0, #31
    address x0, cwd
    add w1, w19, #'A'
    strb w1, [x0]
    mov w1, #':'
    strb w1, [x0, #1]
    mov w1, #'\\'
    strb w1, [x0, #2]
    strb wzr, [x0, #3]
    address x0, scratch_path
    mov x1, #PATH_MAX - 2
    mov x2, #0
    dos 0x47
    cbnz x1, 1f
    address x0, scratch_path
    address x9, scratch_path
    strb wzr, [x9, #PATH_MAX - 2]
    address x1, cwd + 3
    bl strcpy
1:
    add w0, w19, #'A'
    address x2, drive_letters
    ldg x3, drive_count
    mov x1, #0
2:
    cmp x1, x3
    b.hs 3f
    ldrb w4, [x2, x1]
    cmp w4, w0
    b.eq 4f
    add x1, x1, #1
    b 2b
4:
    stg x1, drive_cursor
3:
    leave

// x0 = drive letter. A drive that cannot be read gets a message and the old
// one stays.
drive_switch:
    enter
    sub x19, x0, #'A'
    dos 0x19
    and x20, x0, #31
    add x0, x19, #1
    dos 0x36
    cbnz x1, 8f
    mov x0, x19
    dos 0x0e
    dos 0x19
    and x0, x0, #31
    cmp x0, x19
    b.ne 7f
    // Can its current directory be searched?
    bl set_dta
    cstr x0, "*.*"
    mov x1, #0x16
    dos 0x4e
    cbz x1, 1f
    cmp x0, #18
    b.eq 1f
    mov x21, x0
    mov x0, x20
    dos 0x0e
    mov x0, x21
    b 8f
1:
    bl get_cwd
    bl tree_build
    bl files_load
    leave
7:
    mov x0, #15
8:
    mov x21, x0
    address x0, scratch_path
    add w1, w19, #'A'
    strb w1, [x0]
    mov w1, #':'
    strb w1, [x0, #1]
    strb wzr, [x0, #2]
    mov x0, x21
    address x1, scratch_path
    bl show_error
    bl get_cwd
    leave

// ---------------------------------------------------------------------------
// Directory tree: the nodes in the order they are shown, each with its depth.
// x0 = index. Returns x0 = the node.
node_ptr:
    ldg x1, tree_table
    mov x2, #NODE_SIZE
    madd x0, x0, x2, x1
    ret

// x0 = index, x1 = PATHBUF for "X:\A\B". Returns x0 = 0, or 1 when the path
// would be longer than 255.
node_path:
    enter
    mov x19, x0
    mov x20, x1
    bl node_ptr
    ldrb w21, [x0, #N_DEPTH]    // depth
    cmp x21, #MAX_DEPTH
    b.hs 8f
    // chain[d] = the ancestor at depth d.
    address x22, node_chain
    strh w19, [x22, x21, lsl #1]
    mov x23, x21
    sub x24, x19, #1
1:
    cbz x23, 2f
    tbnz x24, #63, 2f
    mov x0, x24
    bl node_ptr
    ldrb w1, [x0, #N_DEPTH]
    add x2, x1, #1
    cmp x2, x23
    b.ne 11f
    sub x23, x23, #1
    strh w24, [x22, x23, lsl #1]
11:
    sub x24, x24, #1
    b 1b
2:
    address x0, cwd
    ldrb w1, [x0]
    strb w1, [x20]
    mov w1, #':'
    strb w1, [x20, #1]
    mov w1, #'\\'
    strb w1, [x20, #2]
    mov x25, #3                 // length
    mov x23, #1
3:
    cmp x23, x21
    b.hi 6f
    ldrh w0, [x22, x23, lsl #1]
    bl node_ptr
    add x26, x0, #N_NAME
    cmp x25, #3
    b.eq 4f
    cmp x25, #PATH_MAX
    b.hs 8f
    mov w1, #'\\'
    strb w1, [x20, x25]
    add x25, x25, #1
4:
    ldrb w1, [x26], #1
    cbz w1, 5f
    cmp x25, #PATH_MAX
    b.hs 8f
    strb w1, [x20, x25]
    add x25, x25, #1
    b 4b
5:
    add x23, x23, #1
    b 3b
6:
    strb wzr, [x20, x25]
    mov x0, #0
    leave
8:
    strb wzr, [x20]
    mov x0, #1
    leave

// x0 = directory path: makes search_path = path\*.*. Returns x0 = 1 if too long.
make_pattern:
    enter
    mov x19, x0
    bl strlen
    cmp x0, #PATH_MAX - 4
    b.hi 2f
    mov x20, x0
    mov x0, x19
    address x1, search_path
    bl strcpy
    cbz x20, 1f
    ldurb w1, [x0, #-1]
    cmp w1, #'\\'
    b.eq 1f
    mov w1, #'\\'
    strb w1, [x0], #1
1:
    mov x1, x0
    cstr x0, "*.*"
    bl strcpy
    mov x0, #0
    leave
2:
    mov x0, #1
    leave

// Returns x0 = 1 when the DTA holds "." or "..".
dta_is_dots:
    address x1, dta + DTA_NAME
    ldrb w2, [x1]
    cmp w2, #'.'
    b.ne 2f
    ldrb w2, [x1, #1]
    cbz w2, 1f
    cmp w2, #'.'
    b.ne 2f
    ldrb w2, [x1, #2]
    cbnz w2, 2f
1:
    mov x0, #1
    ret
2:
    mov x0, #0
    ret

// Returns x0 = the search attribute mask for directories.
dir_mask:
    ldg x0, opt_hidden
    ldg x1, tree_force
    orr x0, x0, x1
    mov x1, #0x16
    mov x2, #0x10
    cmp x0, #0
    csel x0, x1, x2, ne
    ret

// x0 = node index: does that directory have subdirectories?
node_scan_sub:
    enter
    mov x19, x0
    address x1, node_path_buffer
    bl node_path
    cbnz x0, 3f
    address x0, node_path_buffer
    bl make_pattern
    cbnz x0, 3f
    bl dir_mask
    mov x1, x0
    address x0, search_path
    dos 0x4e
1:
    cbnz x1, 3f
    address x0, dta
    ldr x0, [x0, #DTA_ATTR]
    tbz x0, #4, 2f
    bl dta_is_dots
    cbnz x0, 2f
    mov x0, x19
    bl node_ptr
    ldrb w1, [x0, #N_FLAGS]
    orr w1, w1, #NF_SUB
    strb w1, [x0, #N_FLAGS]
    leave
2:
    dos 0x4f
    b 1b
3:
    leave

// x0 = destination, x1 = source, x2 = bytes; the two may overlap.
move_memory:
    cmp x0, x1
    b.hi 2f
1:
    cbz x2, 3f
    ldrb w3, [x1], #1
    strb w3, [x0], #1
    sub x2, x2, #1
    b 1b
2:
    cbz x2, 3f
    sub x2, x2, #1
    ldrb w3, [x1, x2]
    strb w3, [x0, x2]
    b 2b
3:
    ret

// x0 = node index: shows its subdirectories, in order.
tree_expand:
    enter
    mov x19, x0
    bl node_ptr
    mov x20, x0
    ldrb w1, [x20, #N_FLAGS]
    tbnz w1, #1, 9f
    ldrb w24, [x20, #N_DEPTH]
    cmp x24, #MAX_DEPTH - 2
    b.hs 9f
    bl set_dta
    mov x0, x19
    address x1, node_path_buffer
    bl node_path
    cbnz x0, path_too_long_9f
    address x0, node_path_buffer
    bl make_pattern
    cbnz x0, path_too_long_9f
    mov x21, #0                 // children so far
    bl dir_mask
    mov x1, x0
    address x0, search_path
    dos 0x4e
1:
    cbnz x1, 5f
    address x0, dta
    ldr x0, [x0, #DTA_ATTR]
    tbz x0, #4, 4f
    bl dta_is_dots
    cbnz x0, 4f
    ldg x0, tree_count
    cmp x0, #MAX_NODES
    b.lo 2f
    seti tree_cut, 1
    b 5f
2:
    // Its place among the children already there.
    add x22, x19, #1
    add x23, x22, x21
21:
    cmp x22, x23
    b.hs 3f
    mov x0, x22
    bl node_ptr
    add x0, x0, #N_NAME
    address x1, dta + DTA_NAME
    bl strcmpi
    cmp x0, #0
    b.gt 3f
    add x22, x22, #1
    b 21b
3:
    mov x0, x22
    bl node_ptr
    mov x23, x0
    ldg x2, tree_count
    sub x2, x2, x22
    mov x3, #NODE_SIZE
    mul x2, x2, x3
    mov x1, x23
    add x0, x23, #NODE_SIZE
    bl move_memory
    add w0, w24, #1
    strb w0, [x23, #N_DEPTH]
    strb wzr, [x23, #N_FLAGS]
    strb wzr, [x23, #N_NAME + 255]
    mov x2, #0
31:
    address x0, dta + DTA_NAME
    ldrb w1, [x0, x2]
    add x3, x23, #N_NAME
    strb w1, [x3, x2]
    cbz w1, 32f
    add x2, x2, #1
    cmp x2, #255
    b.lo 31b
32:
    ldg x0, tree_count
    add x0, x0, #1
    stg x0, tree_count
    ldg x0, tree_cur            // the cursor stays on its node
    cmp x0, x22
    b.lt 33f
    add x0, x0, #1
    stg x0, tree_cur
33:
    add x21, x21, #1
4:
    dos 0x4f
    b 1b
5:
    mov x0, x19
    bl node_ptr
    mov x20, x0
    ldrb w1, [x20, #N_FLAGS]
    cbnz x21, 6f
    and w1, w1, #~NF_SUB
    strb w1, [x20, #N_FLAGS]
    leave
6:
    orr w1, w1, #(NF_SUB | NF_OPEN)
    strb w1, [x20, #N_FLAGS]
    mov x22, #1
7:
    cmp x22, x21
    b.hi 9f
    add x0, x19, x22
    bl node_scan_sub
    add x22, x22, #1
    b 7b
9:
    leave
path_too_long_9f:
    leave

// x0 = node index. Returns x0 = how many nodes hang below it.
node_below:
    enter
    mov x19, x0
    bl node_ptr
    ldrb w20, [x0, #N_DEPTH]
    add x21, x19, #1
1:
    ldg x0, tree_count
    cmp x21, x0
    b.hs 2f
    mov x0, x21
    bl node_ptr
    ldrb w1, [x0, #N_DEPTH]
    cmp w1, w20
    b.ls 2f
    add x21, x21, #1
    b 1b
2:
    sub x0, x21, x19
    sub x0, x0, #1
    leave

// x0 = first node, x1 = count: removes them.
tree_remove:
    enter
    mov x19, x0
    mov x20, x1
    cbz x20, 2f
    stg xzr, tree_cut
    add x0, x19, x20
    bl node_ptr
    mov x21, x0
    mov x0, x19
    bl node_ptr
    ldg x2, tree_count
    sub x2, x2, x19
    sub x2, x2, x20
    mov x3, #NODE_SIZE
    mul x2, x2, x3
    mov x1, x21
    bl move_memory
    ldg x0, tree_count
    sub x0, x0, x20
    stg x0, tree_count
    ldg x0, tree_cur
    cmp x0, x19
    b.lt 2f
    sub x0, x0, x20
    cmp x0, x19
    b.ge 1f
    sub x0, x19, #1
1:
    stg x0, tree_cur
2:
    leave

// x0 = node index: hides its subdirectories.
tree_collapse:
    enter
    mov x19, x0
    bl node_below
    cbz x19, 1f                 // the root stays open
    mov x1, x0
    add x0, x19, #1
    bl tree_remove
    mov x0, x19
    bl node_ptr
    ldrb w1, [x0, #N_FLAGS]
    and w1, w1, #~NF_OPEN
    strb w1, [x0, #N_FLAGS]
1:
    leave

tree_expand_current:
    frame
    ldg x0, tree_cur
    bl tree_expand
    unframe

tree_collapse_current:
    frame
    ldg x0, tree_cur
    bl tree_collapse
    unframe

// '*': everything below the current node, without recursion: the children
// appear just after their parent, so one walk down the branch finds them all.
tree_expand_branch:
    enter
    ldg x19, tree_cur
    mov x0, x19
    bl tree_expand
    mov x0, x19
    bl node_ptr
    ldrb w20, [x0, #N_DEPTH]
    add x21, x19, #1
1:
    ldg x0, tree_count
    cmp x21, x0
    b.hs 3f
    mov x0, x21
    bl node_ptr
    ldrb w1, [x0, #N_DEPTH]
    cmp w1, w20
    b.ls 3f
    ldrb w1, [x0, #N_FLAGS]
    tbz w1, #0, 2f
    mov x0, x21
    bl tree_expand
2:
    add x21, x21, #1
    ldg x0, tree_cut
    cbz x0, 1b
3:
    leave

// x0 = parent index, x1 = name. Returns x0 = that child, or -1.
tree_child:
    enter
    mov x19, x0
    mov x20, x1
    bl node_ptr
    ldrb w21, [x0, #N_DEPTH]
    add x22, x19, #1
1:
    ldg x0, tree_count
    cmp x22, x0
    b.hs 3f
    mov x0, x22
    bl node_ptr
    ldrb w1, [x0, #N_DEPTH]
    cmp w1, w21
    b.ls 3f
    add w2, w21, #1
    cmp w1, w2
    b.ne 2f
    add x0, x0, #N_NAME
    mov x1, x20
    bl strcmpi
    cbnz x0, 2f
    mov x0, x22
    leave
2:
    add x22, x22, #1
    b 1b
3:
    mov x0, #-1
    leave

// From the root down to the current directory, the cursor on it.
tree_build:
    enter
    stg xzr, tree_cut
    stg xzr, tree_top
    stg xzr, tree_cur
    stg xzr, tree_force
    seti tree_count, 1
    mov x0, #0
    bl node_ptr
    strb wzr, [x0, #N_DEPTH]
    mov w1, #NF_SUB
    strb w1, [x0, #N_FLAGS]
    strb wzr, [x0, #N_NAME]
    mov x0, #0
    bl tree_expand
    address x19, cwd + 3        // next component
    mov x20, #0                 // node reached
1:
    ldrb w0, [x19]
    cbz w0, 8f
    address x1, component
    mov x2, #0
2:
    ldrb w0, [x19]
    cbz w0, 3f
    add x19, x19, #1
    cmp w0, #'\\'
    b.eq 3f
    cmp x2, #255
    b.hs 2b
    strb w0, [x1, x2]
    add x2, x2, #1
    b 2b
3:
    strb wzr, [x1, x2]
    mov x0, x20
    bl tree_child
    tbz x0, #63, 4f
    // Not among them: a hidden directory, perhaps.
    seti tree_force, 1
    mov x0, x20
    cbz x0, 31f
    bl tree_collapse
    b 32f
31:
    seti tree_count, 1
    mov x0, #0
    bl node_ptr
    mov w1, #NF_SUB
    strb w1, [x0, #N_FLAGS]
32:
    mov x0, x20
    bl tree_expand
    stg xzr, tree_force
    mov x0, x20
    address x1, component
    bl tree_child
    tbnz x0, #63, 8f
4:
    mov x20, x0
    stg x20, tree_cur
    bl tree_expand              // its own children, and siblings are there
    ldg x20, tree_cur
    b 1b
8:
    stg x20, tree_cur
    leave

// The cursor moved: that directory becomes current and its files are listed.
tree_select:
    enter
    ldg x0, tree_cur
    address x1, node_path_buffer
    bl node_path
    cbnz x0, 7f
    address x0, node_path_buffer
    dos 0x3b
    cbnz x1, 8f
    bl get_cwd
    bl files_load
    ldg x0, file_error
    cbz x0, 9f
    address x1, cwd
    bl show_error
9:
    leave
7:
    mov x0, #3
8:
    address x1, node_path_buffer
    bl show_error
    leave

// x0... x19 = the letter typed: the next node whose name starts with it.
tree_jump:
    enter
    mov x0, x19
    bl toupper
    mov x19, x0
    ldg x20, tree_cur
    ldg x21, tree_count
    mov x22, #1
1:
    cmp x22, x21
    b.hi 3f
    add x0, x20, x22
    udiv x1, x0, x21
    msub x23, x1, x21, x0
    mov x0, x23
    bl node_ptr
    ldrb w0, [x0, #N_NAME]
    bl toupper
    cmp w0, w19
    b.eq 2f
    add x22, x22, #1
    b 1b
2:
    stg x23, tree_cur
3:
    leave

// ---------------------------------------------------------------------------
// The file list of the current directory.
// x0 = index. Returns x0 = the entry.
file_ptr:
    ldg x1, file_table
    add x0, x1, x0, lsl #5
    ret

// x0 = index. Returns x0 = its name.
file_name:
    frame
    bl file_ptr
    ldr w1, [x0, #FE_NAME]
    ldg x0, name_pool
    add x0, x0, x1
    unframe

// Returns x0 = the current file's name, or 0 in an empty list.
current_file:
    ldg x1, file_count
    cbz x1, 1f
    ldg x0, file_cur
    b file_name
1:
    mov x0, #0
    ret

files_load:
    enter
    stg xzr, file_count
    stg xzr, file_cur
    stg xzr, file_top
    stg xzr, file_cut
    stg xzr, file_error
    stg xzr, marked_count
    bl set_dta
    ldg x0, opt_hidden
    mov x1, #6
    cmp x0, #0
    csel x1, x1, xzr, ne
    address x0, opt_pattern
    dos 0x4e
    mov x19, #0                 // pool used
    mov x20, #0                 // entries
1:
    cbnz x1, 6f
    address x0, dta
    ldr x2, [x0, #DTA_ATTR]
    tst x2, #0x18
    b.ne 5f
    add x0, x0, #DTA_NAME
    bl strlen
    mov x21, x0
    cmp x20, #MAX_FILES
    b.hs 7f
    add x0, x19, x21
    add x0, x0, #1
    cmp x0, #POOL_SIZE
    b.hi 7f
    mov x0, x20
    bl file_ptr
    mov x22, x0
    address x3, dta
    ldr x4, [x3, #DTA_SIZE]
    str x4, [x22, #FE_BYTES]
    str w19, [x22, #FE_NAME]
    ldrh w4, [x3, #DTA_DATE]
    strh w4, [x22, #FE_DATE]
    ldrh w4, [x3, #DTA_TIME]
    strh w4, [x22, #FE_TIME]
    ldr x4, [x3, #DTA_ATTR]
    strb w4, [x22, #FE_ATTR]
    strb wzr, [x22, #FE_MARK]
    str w20, [x22, #FE_SEQ]
    ldg x0, name_pool
    add x1, x0, x19
    address x0, dta + DTA_NAME
    bl strcpy
    add x19, x19, x21
    add x19, x19, #1
    add x20, x20, #1
5:
    dos 0x4f
    b 1b
6:
    cmp x0, #18
    b.eq 8f
    cmp x0, #2
    b.eq 8f
    stg x0, file_error
    b 8f
7:
    seti file_cut, 1
8:
    stg x20, file_count
    bl files_sort
    leave

// Reads the list again, the cursor staying on the same name if it still is
// there, else near where it was.
files_reload:
    enter
    ldg x19, file_cur
    ldg x20, file_top
    address x0, keep_name
    strb wzr, [x0]
    bl current_file
    cbz x0, 1f
    address x1, keep_name
    bl strcpy
1:
    bl files_load
    stg x19, file_cur
    stg x20, file_top
    mov x21, #0
2:
    ldg x0, file_count
    cmp x21, x0
    b.hs 3f
    mov x0, x21
    bl file_name
    address x1, keep_name
    bl strcmpi
    cbz x0, 4f
    add x21, x21, #1
    b 2b
4:
    stg x21, file_cur
3:
    address x0, file_cur
    address x1, file_top
    ldg x2, file_count
    ldg x3, pane_height
    bl list_fix
    leave

// x0, x1 = entries. Returns x0 < 0, 0 or > 0 by the chosen order.
file_compare:
    enter
    mov x19, x0
    mov x20, x1
    ldg x21, opt_sort
    cmp x21, #4                 // disk order
    b.eq 8f
    ldr w0, [x19, #FE_NAME]
    ldg x22, name_pool
    add x23, x22, x0
    ldr w0, [x20, #FE_NAME]
    add x24, x22, x0
    cmp x21, #1
    b.ne 2f
    mov x0, x23
    bl extension
    mov x25, x0
    mov x0, x24
    bl extension
    mov x1, x0
    mov x0, x25
    bl strcmpi
    cbnz x0, 9f
    b 5f
2:
    cmp x21, #2
    b.ne 3f
    // date:time as one number
    ldrh w0, [x19, #FE_DATE]
    ldrh w1, [x19, #FE_TIME]
    orr w0, w1, w0, lsl #16
    ldrh w2, [x20, #FE_DATE]
    ldrh w1, [x20, #FE_TIME]
    orr w1, w1, w2, lsl #16
    cmp w0, w1
    b.eq 5f
    mov x0, #-1                 // newest first
    cneg x0, x0, lo
    b 9f
3:
    cmp x21, #3
    b.ne 5f
    ldr x0, [x19, #FE_BYTES]
    ldr x1, [x20, #FE_BYTES]
    cmp x0, x1
    b.eq 5f
    mov x0, #1
    cneg x0, x0, lo
    b 9f
5:
    mov x0, x23
    mov x1, x24
    bl strcmpi
    cbnz x0, 9f
8:
    ldr w0, [x19, #FE_SEQ]
    ldr w1, [x20, #FE_SEQ]
    sub x0, x0, x1
9:
    leave

// x0 = name. Returns x0 = the text after its last '.', or its end.
extension:
    mov x1, #0
1:
    ldrb w2, [x0], #1
    cbz w2, 2f
    cmp w2, #'.'
    csel x1, x0, x1, eq
    b 1b
2:
    sub x0, x0, #1
    cmp x1, #0
    csel x0, x0, x1, eq
    ret

// x0, x1 = entries to exchange.
file_swap:
    ldp x2, x3, [x0]
    ldp x4, x5, [x0, #16]
    ldp x6, x7, [x1]
    ldp x8, x9, [x1, #16]
    stp x6, x7, [x0]
    stp x8, x9, [x0, #16]
    stp x2, x3, [x1]
    stp x4, x5, [x1, #16]
    ret

// Shell sort.
files_sort:
    enter
    ldg x19, file_count
    cmp x19, #2
    b.lo 9f
    mov x20, #1                 // gap
1:
    add x0, x20, x20, lsl #1
    add x0, x0, #1
    cmp x0, x19
    b.hs 2f
    mov x20, x0
    b 1b
2:
    mov x21, x20                // i
3:
    cmp x21, x19
    b.hs 6f
    mov x22, x21                // j
4:
    cmp x22, x20
    b.lo 5f
    sub x0, x22, x20
    bl file_ptr
    mov x23, x0
    mov x0, x22
    bl file_ptr
    mov x24, x0
    mov x0, x23
    mov x1, x24
    bl file_compare
    cmp x0, #0
    b.le 5f
    mov x0, x23
    mov x1, x24
    bl file_swap
    sub x22, x22, x20
    b 4b
5:
    add x21, x21, #1
    b 3b
6:
    mov x0, #3
    udiv x20, x20, x0
    cbnz x20, 2b
9:
    leave

files_toggle_mark:
    enter
    ldg x0, file_count
    cbz x0, 9f
    ldg x19, file_cur
    mov x0, x19
    bl file_ptr
    ldrb w1, [x0, #FE_MARK]
    eor w1, w1, #1
    strb w1, [x0, #FE_MARK]
    ldg x2, marked_count
    add x3, x2, #1
    sub x4, x2, #1
    cmp w1, #0
    csel x2, x3, x4, ne
    stg x2, marked_count
    add x19, x19, #1
    ldg x0, file_count
    cmp x19, x0
    b.hs 9f
    stg x19, file_cur
9:
    leave

// x0 = 1 to mark everything, 0 nothing.
files_mark_all:
    enter
    mov x19, x0
    mov x20, #0
1:
    ldg x0, file_count
    cmp x20, x0
    b.hs 2f
    mov x0, x20
    bl file_ptr
    strb w19, [x0, #FE_MARK]
    add x20, x20, #1
    b 1b
2:
    mul x20, x20, x19
    stg x20, marked_count
    leave

// x19 = the letter typed.
files_jump:
    enter
    mov x0, x19
    bl toupper
    mov x19, x0
    ldg x20, file_cur
    ldg x21, file_count
    mov x22, #1
1:
    cmp x22, x21
    b.hi 3f
    add x0, x20, x22
    udiv x1, x0, x21
    msub x23, x1, x21, x0
    mov x0, x23
    bl file_name
    ldrb w0, [x0]
    bl toupper
    cmp w0, w19
    b.eq 2f
    add x22, x22, #1
    b 1b
2:
    stg x23, file_cur
3:
    leave

// ---------------------------------------------------------------------------
// The main screen, into want_ch/want_at. Dialogs are drawn on top of it.
render:
    enter
    bl scr_clear
    ldg x19, view
    ldg x20, focus
    // Title and menu bar.
    mov x0, #0
    mov x1, #0
    mov x2, #COLS
    mov x3, #' '
    mov x4, #A_SEL
    bl scr_fill
    mov x0, #0
    mov x1, #33
    mov x2, #13
    cstr x3, "ARM DOS Shell"
    mov x4, #A_SEL
    bl scr_text
    bl menu_bar_draw
    // Current path.
    mov x0, #2
    mov x1, #0
    mov x2, #COLS
    address x3, cwd
    mov x4, #A_TEXT
    bl scr_name
    // Sizes of the panes.
    mov x0, #11
    mov x1, #19
    cmp x19, #V_BOTH
    csel x0, x0, x1, eq
    stg x0, pane_height
    mov x0, #7
    cmp x19, #V_PROGS
    csel x0, x1, x0, eq
    stg x0, prog_height
    cmp x19, #V_PROGS
    b.eq 3f
    bl render_drives
    bl render_tree
    bl render_files
    cmp x19, #V_BOTH
    b.ne 4f
    mov x0, #16
    mov x1, #17
    bl render_programs
    b 4f
3:
    mov x0, #4
    mov x1, #5
    bl render_programs
4:
    mov x0, #24
    mov x1, #0
    mov x2, #COLS
    cstr x3, "F10=Actions  Tab=Next  Enter=Open  F9=View  Shift+F9=Command Prompt"
    mov x4, #A_TITLE
    bl scr_padded
    leave

render_drives:
    enter
    mov x19, #0
    mov x20, #1                 // column
    address x0, cwd
    ldrb w23, [x0]              // the current drive
1:
    ldg x0, drive_count
    cmp x19, x0
    b.hs 9f
    cmp x20, #COLS - 6
    b.hi 9f
    address x0, drive_letters
    ldrb w21, [x0, x19]
    address x0, drive_text
    mov w1, #'['
    strb w1, [x0]
    strb w21, [x0, #1]
    mov w1, #':'
    strb w1, [x0, #2]
    mov w1, #']'
    strb w1, [x0, #3]
    strb wzr, [x0, #4]
    mov x22, #A_TEXT
    ldg x0, focus
    cmp x0, #F_DRIVES
    b.ne 2f
    ldg x0, drive_cursor
    cmp x0, x19
    b.ne 3f
    mov x22, #A_SEL
    mov x0, #3
    add x1, x20, #1
    bl cursor_set
    b 3f
2:
    cmp w21, w23                // unfocused: a mark on the current one
    b.ne 3f
    mov x0, #3
    sub x1, x20, #1
    mov x2, #'>'
    mov x3, #A_TEXT
    bl scr_put
3:
    mov x0, #3
    mov x1, x20
    mov x2, #4
    address x3, drive_text
    mov x4, x22
    bl scr_text
    add x20, x20, #5
    add x19, x19, #1
    b 1b
9:
    leave

// A pane title. x0 = column, x1 = width, x2 = text, x3 = focused.
render_title:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #A_TITLE
    mov x1, #A_SEL
    cmp x3, #0
    csel x22, x1, x0, ne
    mov x0, #4
    mov x1, x19
    mov x2, x20
    mov x3, #' '
    mov x4, x22
    bl scr_fill
    mov x0, #4
    add x1, x19, #1
    sub x2, x20, #2
    mov x3, x21
    mov x4, x22
    bl scr_name
    leave

render_tree:
    enter
    address x0, title_buffer
    cstr x1, "Directory Tree"
    bl append
    ldg x1, tree_cut
    cbz x1, 1f
    cstr x1, " (list cut)"
    bl append
1:
    mov x0, #0
    mov x1, #28
    address x2, title_buffer
    ldg x4, focus
    cmp x4, #F_TREE
    cset x3, eq
    bl render_title
    address x0, tree_cur
    address x1, tree_top
    ldg x2, tree_count
    ldg x3, pane_height
    bl list_fix
    mov x19, #0                 // screen line
2:
    ldg x0, pane_height
    cmp x19, x0
    b.hs 9f
    add x22, x19, #5            // row
    mov x0, x22
    mov x1, #28
    mov x2, #L_V
    bl 7f
    ldg x0, tree_top
    add x20, x0, x19            // node
    ldg x0, tree_count
    cmp x20, x0
    b.hs 6f
    mov x23, #A_TEXT
    ldg x0, tree_cur
    cmp x0, x20
    cset x24, eq
    b.ne 3f
    ldg x0, focus
    cmp x0, #F_TREE
    b.ne 3f
    mov x23, #A_SEL
    mov x0, x22
    mov x1, #0
    bl cursor_set
3:
    mov x0, x22
    mov x1, #0
    mov x2, #28
    mov x3, #' '
    mov x4, x23
    bl scr_fill
    cbz x24, 31f
    cmp x23, #A_SEL
    b.eq 31f
    mov x0, x22
    mov x1, #0
    mov x2, #'>'
    mov x3, x23
    bl scr_put
31:
    mov x0, x20
    bl node_ptr
    mov x21, x0
    ldrb w25, [x21, #N_DEPTH]
    lsl x25, x25, #1
    mov x0, #14
    cmp x25, x0
    csel x25, x0, x25, hi
    add x25, x25, #1            // column
    ldrb w1, [x21, #N_FLAGS]
    cstr x3, "[ ]"
    tbz w1, #0, 32f
    cstr x3, "[+]"
32:
    tbz w1, #1, 33f
    cstr x3, "[-]"
33:
    mov x0, x22
    mov x1, x25
    mov x2, #3
    mov x4, x23
    bl scr_text
    add x3, x21, #N_NAME
    cbnz x20, 34f
    address x3, root_name
    address x0, cwd
    ldrb w1, [x0]
    strb w1, [x3]
34:
    add x1, x25, #4
    mov x2, #28
    sub x2, x2, x1
    mov x0, x22
    mov x4, x23
    bl scr_name
6:
    add x19, x19, #1
    b 2b
7:  // x0 = row, x1 = column, x2 = L_*: a line character
    stp x29, x30, [sp, #-32]!
    stp x0, x1, [sp, #16]
    mov x0, x2
    bl line_char
    mov x2, x0
    ldp x0, x1, [sp, #16]
    mov x3, #A_TEXT
    bl scr_put
    ldp x29, x30, [sp], #32
    ret
9:
    leave

render_files:
    enter
    address x0, title_buffer
    address x1, cwd
    bl append
    ldurb w1, [x0, #-1]
    cmp w1, #'\\'
    b.eq 1f
    mov w1, #'\\'
    strb w1, [x0], #1
1:
    address x1, opt_pattern
    bl append
    mov x19, x0
    ldg x1, file_cut
    cbz x1, 2f
    cstr x1, " (list cut)"
    bl append
    mov x19, x0
2:
    ldg x1, file_error
    cbz x1, 3f
    cstr x1, " (read error)"
    mov x0, x19
    bl append
3:
    // The end of a long title says more than its start.
    address x20, title_buffer
    mov x0, x20
    bl strlen
    subs x0, x0, #48
    b.ls 31f
    add x20, x20, x0
31:
    mov x0, #29
    mov x1, #51
    mov x2, x20
    ldg x4, focus
    cmp x4, #F_FILES
    cset x3, eq
    bl render_title
    address x0, file_cur
    address x1, file_top
    ldg x2, file_count
    ldg x3, pane_height
    bl list_fix
    mov x19, #0
4:
    ldg x0, pane_height
    cmp x19, x0
    b.hs 8f
    add x22, x19, #5
    ldg x0, file_top
    add x20, x0, x19
    ldg x0, file_count
    cmp x20, x0
    b.hs 7f
    mov x0, x20
    bl file_ptr
    mov x21, x0
    mov x23, #A_TEXT
    ldg x0, file_cur
    cmp x0, x20
    cset x24, eq
    b.ne 5f
    ldg x0, focus
    cmp x0, #F_FILES
    b.ne 5f
    mov x23, #A_SEL
    mov x0, x22
    mov x1, #30
    bl cursor_set
5:
    mov x0, x22
    mov x1, #29
    mov x2, #50
    mov x3, #' '
    mov x4, x23
    bl scr_fill
    mov x2, #' '
    cbz x24, 51f
    cmp x23, #A_SEL
    b.eq 51f
    mov x2, #'>'
51:
    ldrb w0, [x21, #FE_MARK]
    cbz w0, 52f
    mov x2, #'*'
52:
    mov x0, x22
    mov x1, #29
    mov x3, x23
    bl scr_put
    mov x0, x20
    bl file_name
    mov x3, x0
    mov x0, x22
    mov x1, #30
    mov x2, #25
    mov x4, x23
    bl scr_name
    // Size, right aligned in 13 columns, and date.
    address x0, size_text
    ldr x1, [x21, #FE_BYTES]
    bl append_commas
    address x1, size_text
    sub x2, x0, x1              // characters
    mov x3, #13
    subs x3, x3, x2
    csel x3, x3, xzr, hs
    mov x0, x22
    add x1, x3, #56
    address x3, size_text
    mov x4, x23
    bl scr_text
    ldrh w24, [x21, #FE_DATE]
    address x0, date_text
    ubfx w1, w24, #5, #4
    bl append_two
    mov w1, #'-'
    strb w1, [x0], #1
    and w1, w24, #31
    bl append_two
    mov w1, #'-'
    strb w1, [x0], #1
    ubfx w1, w24, #9, #7
    add w1, w1, #80
    bl append_two
    mov x0, x22
    mov x1, #70
    mov x2, #8
    address x3, date_text
    mov x4, x23
    bl scr_text
7:
    add x19, x19, #1
    b 4b
8:
    // A scroll mark when the list does not fit.
    ldg x19, file_count
    ldg x20, pane_height
    cmp x19, x20
    b.ls 9f
    ldg x0, file_top
    sub x1, x20, #1
    mul x0, x0, x1
    sub x1, x19, x20
    udiv x0, x0, x1
    add x0, x0, #5
    mov x1, #79
    mov x2, #'#'
    mov x3, #A_TITLE
    bl scr_put
9:
    leave

// x0 = title row, x1 = first list row.
render_programs:
    enter
    mov x25, x0
    mov x26, x1
    bl program_view_build
    mov x0, x25
    mov x1, #0
    mov x2, #COLS
    mov x3, #' '
    mov x4, #A_TITLE
    ldg x5, focus
    mov x6, #A_SEL
    cmp x5, #F_PROGS
    csel x4, x6, x4, eq
    mov x27, x4
    bl scr_fill
    bl program_group_title
    mov x3, x0
    mov x0, x25
    mov x1, #2
    mov x2, #70
    mov x4, x27
    bl scr_name
    address x0, prog_cur
    address x1, prog_top
    ldg x2, view_count
    ldg x3, prog_height
    bl list_fix
    mov x19, #0
1:
    ldg x0, prog_height
    cmp x19, x0
    b.hs 9f
    ldg x0, prog_top
    add x20, x0, x19
    ldg x0, view_count
    cmp x20, x0
    b.hs 9f
    add x22, x26, x19
    mov x23, #A_TEXT
    ldg x0, prog_cur
    cmp x0, x20
    cset x24, eq
    b.ne 2f
    ldg x0, focus
    cmp x0, #F_PROGS
    b.ne 2f
    mov x23, #A_SEL
    mov x0, x22
    mov x1, #2
    bl cursor_set
2:
    mov x0, x22
    mov x1, #0
    mov x2, #COLS
    mov x3, #' '
    mov x4, x23
    bl scr_fill
    cbz x24, 3f
    cmp x23, #A_SEL
    b.eq 3f
    mov x0, x22
    mov x1, #0
    mov x2, #'>'
    mov x3, x23
    bl scr_put
3:
    mov x0, x20
    bl program_view_title
    mov x3, x0
    mov x0, x22
    mov x1, #2
    mov x2, #76
    mov x4, x23
    bl scr_name
    add x19, x19, #1
    b 1b
9:
    leave

.section .data
root_name: .asciz "A:\\"

buffer dta, 280
buffer cwd, 520
buffer scratch_path, PATHBUF
buffer node_path_buffer, PATHBUF
buffer search_path, PATHBUF
buffer component, PATHBUF
buffer keep_name, PATHBUF
buffer node_chain, MAX_DEPTH * 2
buffer title_buffer, 600
buffer size_text, 32
buffer date_text, 16
buffer drive_text, 8
buffer drive_letters, 32
var drive_count
var drive_cursor
var tree_table
var tree_count
var tree_cur
var tree_top
var tree_cut
var tree_force
var file_table
var name_pool
var file_count
var file_cur
var file_top
var file_cut
var file_error
var marked_count
var pane_height
var prog_height
var opt_hidden
var opt_sort
.section .data
opt_pattern:
    .asciz "*.*"
    .space 60
