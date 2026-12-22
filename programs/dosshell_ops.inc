// SPDX-License-Identifier: MIT
// DOSSHELL: what the File, Options and Tree commands do, and the file
// viewer. The current directory is always the one listed, so files are named
// relative to it and cannot make a path too long.
.equ COPY_SIZE, 65536
.equ TRUENAME_CUT, 125      // 60h cuts long names at about this length

.section .text
// x0 = index to start at. Returns x0 = the next file to act on (the marked
// ones, or else the current one), or -1.
target_next:
    enter
    mov x19, x0
    ldg x1, marked_count
    cbnz x1, 1f
    ldg x1, file_cur
    ldg x2, file_count
    cmp x2, #0
    ccmp x19, x1, #2, ne        // start <= current, in a non-empty list
    mov x0, #-1
    csel x0, x1, x0, ls
    leave
1:
    ldg x1, file_count
    cmp x19, x1
    b.hs 3f
    mov x0, x19
    bl file_ptr
    ldrb w1, [x0, #FE_MARK]
    cbnz w1, 2f
    add x19, x19, #1
    b 1b
2:
    mov x0, x19
    leave
3:
    mov x0, #-1
    leave

// Returns x0 = how many files that is.
target_count:
    ldg x0, marked_count
    cbnz x0, 1f
    ldg x1, file_count
    cmp x1, #0
    cset x0, ne
1:
    ret

// Returns x0 = a description of the targets for a dialog: a name, or
// "N files".
target_label:
    frame
    bl target_count
    cmp x0, #1
    b.ne 1f
    mov x0, #0
    bl target_next
    bl file_name
    unframe
1:
    mov x1, x0
    address x0, label_text
    bl append_number
    cstr x1, " files"
    bl append
    address x0, label_text
    unframe

// x0 = a 260-byte field: trims blanks at both ends in place.
trim_field:
    enter
    mov x19, x0
    bl rtrim
    mov x0, x19
    bl skip_blanks
    mov x1, x19
    bl strcpy
    leave

// x0 = path: does it name an existing directory?
names_directory:
    enter
    mov x19, x0
    bl strlen
    cbz x0, 2f
    add x1, x19, x0
    ldurb w1, [x1, #-1]
    cmp w1, #'\\'
    b.eq 1f
    cmp w1, #'/'
    b.eq 1f
    cmp w1, #':'
    b.eq 1f
    ldrb w1, [x19]
    cmp w1, #'.'
    b.ne 3f
    cmp x0, #1
    b.eq 1f
    ldrb w1, [x19, #1]
    cmp w1, #'.'
    b.ne 3f
    cmp x0, #2
    b.eq 1f
3:
    mov x0, x19
    mov x1, #0
    dos 0x43
    cbnz x1, 2f
    tbz x0, #4, 2f
1:
    mov x0, #1
    leave
2:
    mov x0, #0
    leave

// x0 = directory, x1 = name, x2 = PATHBUF. Returns x0 = 1 if too long.
join_checked:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl strlen
    mov x22, x0
    mov x0, x20
    bl strlen
    add x0, x0, x22
    add x0, x0, #1
    cmp x0, #PATH_MAX
    b.hi 1f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl join_path
    mov x0, #0
    leave
1:
    mov x0, #1
    leave

cmd_copy:
    mov x0, #0
    b transfer_files
cmd_move:
    mov x0, #1

// x0 = 1 to move.
transfer_files:
    enter
    mov x19, x0                 // move
    ldg x0, focus
    cmp x0, #F_PROGS
    b.eq 9f
    bl target_count
    mov x20, x0
    cbz x20, 9f
    address x21, dest_field
    strb wzr, [x21]
    cstr x0, "Copy File"
    cstr x1, "Move File"
    cmp x19, #0
    csel x22, x1, x0, ne
    bl target_label
    mov x1, x0
    mov x0, x22
    cstr x2, "To:"
    mov x3, x21
    mov x4, #PATH_MAX
    bl input_box
    cbz x0, 9f
    mov x0, x21
    bl trim_field
    ldrb w0, [x21]
    cbz w0, 9f
    mov x0, x21
    bl has_wild
    cbnz x0, 7f
    mov x0, x21
    bl names_directory
    mov x23, x0                 // into a directory
    cbnz x23, 1f
    cmp x20, #1
    b.hi 6f
1:
    mov x24, #0
2:
    mov x0, x24
    bl target_next
    tbnz x0, #63, 8f
    mov x24, x0
    bl file_name
    mov x25, x0
    mov x26, x21                // destination
    cbz x23, 3f
    mov x0, x21
    mov x1, x25
    address x2, dest_path
    bl join_checked
    cbnz x0, 5f
    address x26, dest_path
3:
    mov x0, x25
    mov x1, x26
    mov x2, x19
    bl transfer
    cbnz x0, 8f                 // failed or given up: stop
    add x24, x24, #1
    b 2b
5:
    cstr x0, "The destination path is too long."
    bl show_notice
    b 8f
6:
    cstr x0, "Several files can only go to an existing directory."
    bl show_notice
    b 9f
7:
    cstr x0, "The destination cannot contain * or ?."
    bl show_notice
    b 9f
8:
    bl files_reload
9:
    leave

// x0 = source, x1 = destination, x2 = 1 to move. Returns x0 = 0 to go on.
// The new file is written under a temporary name, so that an existing
// destination is only replaced by a complete copy.
transfer:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x19
    mov x1, #0
    dos 0x3d
    cbnz x1, src_error
    mov x22, x0                 // source handle
    // Never onto itself, whatever the two are called.
    mov x0, x19
    address x1, true_source
    dos 0x60
    cbnz x1, src_close_error
    mov x0, x20
    address x1, true_dest
    dos 0x60
    cbnz x1, dst_close_error
    address x0, true_dest
    ldrb w0, [x0, #2]
    cmp w0, #'/'                // a device
    b.eq 80f
    address x0, true_source
    address x1, true_dest
    bl strcmp
    cbnz x0, 2f
    address x0, true_source
    bl strlen
    cmp x0, #TRUENAME_CUT
    b.lo 81f
    // Cut names: ask SHARE. A file open deny-all cannot be opened again.
    mov x0, x22
    dos 0x3e
    mov x0, x19
    mov x1, #0x10
    dos 0x3d
    cbnz x1, src_error
    mov x22, x0
    mov x0, x20
    mov x1, #0
    dos 0x3d
    cbnz x1, 1f
    dos 0x3e                    // another file after all
    b 2f
1:
    cmp x0, #32
    b.eq 81f
2:
    mov x0, x20
    mov x1, #0
    dos 0x43
    mov x23, #0                 // destination exists
    mov x26, #0                 // and its attributes
    cbnz x1, 3f
    tbnz x0, #4, 82f
    mov x26, x0
    mov x23, #1
    b 4f
3:
    cmp x0, #2
    b.ne dst_close_error
4:
    mov x0, x19
    mov x1, #0
    dos 0x43
    cbnz x1, src_close_error
    mov x24, x0                 // source attributes
    cbz x23, 5f
    // A read-only destination is always asked about.
    cstr x2, "This file is read-only. Replace it anyway?"
    tbnz x26, #0, 41f
    ldg x0, opt_confirm_replace
    cbz x0, 5f
    cstr x2, "This file exists. Replace it?"
41:
    cstr x0, "Replace"
    mov x1, x20
    mov x3, #2
    bl message_box
    cmp x0, #1
    b.eq 5f
    mov x25, x0
    mov x0, x22
    dos 0x3e
    cmp x25, #2                 // Esc ends the whole operation
    cset x0, eq
    leave
5:
    cbz x21, copy_file
    address x0, true_source
    ldrb w0, [x0]
    address x1, true_dest
    ldrb w1, [x1]
    cmp w0, w1
    b.ne copy_file
    // A move on one drive is a rename. An old destination is set aside
    // until the rename has worked.
    mov x0, x22
    dos 0x3e
    cbz x23, 6f
    mov x0, x20
    bl temporary_name
    cbnz x0, dst_error_code
    tbz x26, #0, 51f            // a read-only file cannot be renamed
    mov x0, x20
    mov x1, #1
    mov x2, #0x26
    and x2, x26, x2
    dos 0x43
    cbnz x1, dst_error
51:
    mov x0, x20
    address x1, temp_path
    dos 0x56
    cbz x1, 6f
    mov x25, x0
    bl restore_read_only
    mov x0, x25
    b dst_error_code
6:
    mov x0, x19
    mov x1, x20
    dos 0x56
    cbnz x1, 7f
    cbz x23, 61f
    address x0, temp_path
    mov x1, #1
    mov x2, #0x20
    dos 0x43
    address x0, temp_path
    dos 0x41
61:
    mov x0, #0
    leave
7:
    mov x25, x0
    cbz x23, 71f
    address x0, temp_path
    mov x1, x20
    dos 0x56
    bl restore_read_only
71:
    cmp x25, #17                // JOIN: really another drive
    b.ne 72f
    mov x0, x19
    mov x1, #0
    dos 0x3d
    cbnz x1, src_error
    mov x22, x0
    b copy_file
72:
    mov x0, x25
    mov x1, x19
    bl show_error
    mov x0, #1
    leave
80:
    cstr x25, "A device cannot be the destination."
    b 83f
81:
    cstr x25, "A file cannot be copied or moved onto itself."
    b 83f
82:
    mov x0, x22
    dos 0x3e
    mov x0, #5
    b dst_error_code
83:
    mov x0, x22
    dos 0x3e
    mov x0, x25
    bl show_notice
    mov x0, #1
    leave
src_close_error:
    mov x25, x0
    mov x0, x22
    dos 0x3e
    mov x0, x25
src_error:
    mov x1, x19
    bl show_error
    mov x0, #1
    leave
dst_close_error:
    mov x25, x0
    mov x0, x22
    dos 0x3e
    mov x0, x25
    b dst_error_code
dst_error:
dst_error_code:
    mov x1, x20
    bl show_error
    mov x0, #1
    leave

// Part of transfer: a kept destination x20 gets its attributes x26 back.
restore_read_only:
    tbz x26, #0, 1f
    stp x29, x30, [sp, #-16]!
    mov x0, x20
    mov x1, #1
    mov x2, #0x27
    and x2, x26, x2
    dos 0x43
    ldp x29, x30, [sp], #16
1:
    ret

// The rest of transfer: x22 = the open source.
copy_file:
    mov x0, x20
    bl temporary_path
    cbnz x0, dst_close_error
    address x0, temp_path
    mov x1, #0
    dos 0x5a
    cbnz x1, dst_close_error
    mov x25, x0                 // new file
    mov x0, #COPY_SIZE
    dos 0x48
    cbnz x1, 5f
    mov x26, x0                 // buffer
1:
    mov x0, x22
    mov x1, x26
    mov x2, #COPY_SIZE
    dos 0x3f
    cbnz x1, 3f
    cbz x0, 2f
    mov x27, x0
    mov x2, x0
    mov x0, x25
    mov x1, x26
    dos 0x40
    cbnz x1, 4f
    cmp x0, x27
    b.eq 1b
    mov x0, #39                 // a short write: the disk is full
    b 4f
2:
    mov x0, x22
    mov x1, #0
    dos 0x57
    cbnz x1, 3f
    mov x0, x25
    mov x1, #1
    dos 0x57
    cbnz x1, 4f
    mov x0, x25
    dos 0x3e
    mov x27, x0
    mov x28, x1
    mov x0, x26
    dos 0x49
    mov x0, x22
    dos 0x3e
    mov x0, x27
    cbnz x28, 8f
    b 6f
3:                              // reading failed
    mov x27, x0
    mov x28, x19
    b 41f
4:                              // writing failed
    mov x27, x0
    mov x28, x20
    cmp x0, #5                  // how a full disk reads on a file of our own
    b.ne 41f
    address x0, true_dest
    ldrb w0, [x0]
    sub w0, w0, #('A' - 1)
    dos 0x36
    cbnz x1, 41f
    mul x0, x0, x2              // bytes free
    cmp x0, #COPY_SIZE
    b.hs 41f
    mov x27, #39
41:
    mov x0, x26
    dos 0x49
    b 7f
5:
    mov x27, x0
    mov x28, x20
7:
    mov x0, x25
    dos 0x3e
    mov x0, x22
    dos 0x3e
    address x0, temp_path
    dos 0x41
    mov x0, x27
    mov x1, x28
    bl show_error
    mov x0, #1
    leave
8:                              // closing the new file failed
    mov x27, x0
    address x0, temp_path
    dos 0x41
    mov x0, x27
    b dst_error_code
6:
    cbz x23, 61f
    mov x0, x20
    mov x1, #1
    mov x2, #0x20
    dos 0x43
    mov x0, x20
    dos 0x41
    cbnz x1, 8b
61:
    address x0, temp_path
    mov x1, x20
    dos 0x56
    cbz x1, 62f
    // If the old file is gone, the copy is all there is: keep it.
    cbz x23, 8b
    mov x27, x0
    address x1, temp_path
    bl show_error
    mov x0, x27
    b dst_error_code
62:
    mov x0, x20
    mov x1, #1
    mov x2, #0x27
    and x2, x24, x2
    dos 0x43
    cbnz x1, dst_error
    cbz x21, 63f
    mov x0, x19
    mov x1, #1
    mov x2, #0x26
    and x2, x24, x2
    dos 0x43
    mov x0, x19
    dos 0x41
    cbz x1, 63f
    mov x25, x0
    mov x0, x19
    mov x1, #1
    mov x2, #0x27
    and x2, x24, x2
    dos 0x43
    mov x0, x25
    b src_error
63:
    mov x0, #0
    leave

// x0 = a file's path: temp_path = its directory, ready for 5Ah. Returns
// x0 = 0, or a DOS error code.
temporary_path:
    enter
    mov x19, x0
    mov x20, #0                 // length of the directory part
    mov x21, #0
1:
    ldrb w1, [x19, x21]
    cbz w1, 2f
    add x21, x21, #1
    cmp w1, #'\\'
    b.eq 11f
    cmp w1, #'/'
    b.eq 11f
    cmp w1, #':'
    b.ne 1b
11:
    mov x20, x21
    b 1b
2:
    cmp x20, #PATH_MAX - 15
    b.hi 9f
    address x0, temp_path
    mov x1, x19
    mov x2, x20
    bl move_memory
    address x0, temp_path
    cbz x20, 3f
    add x1, x0, x20
    ldurb w2, [x1, #-1]
    cmp w2, #':'
    b.ne 4f
3:
    add x1, x0, x20
    mov w2, #'.'
    strb w2, [x1], #1
    mov w2, #'\\'
    strb w2, [x1], #1
    strb wzr, [x1]
    mov x0, #0
    leave
4:
    strb wzr, [x1]
    mov x0, #0
    leave
9:
    mov x0, #3
    leave

// x0 = a file's path: temp_path = a name not in use beside it.
temporary_name:
    frame
    bl temporary_path
    cbnz x0, 1f
    address x0, temp_path
    mov x1, #0
    dos 0x5a
    cbnz x1, 1f
    dos 0x3e
    address x0, temp_path
    dos 0x41
    cbnz x1, 1f
    mov x0, #0
1:
    unframe

// ---------------------------------------------------------------------------
cmd_delete:
    ldg x0, focus
    cmp x0, #F_PROGS
    b.eq program_delete
    cmp x0, #F_TREE
    b.eq directory_delete

files_delete:
    enter
    bl target_count
    mov x20, x0
    cbz x20, 9f
    mov x21, #1                 // Enter/Esc for one file, y/n/Esc for more
    mov x0, #2
    cmp x20, #1
    csel x21, x0, x21, hi
    mov x19, #0
1:
    mov x0, x19
    bl target_next
    tbnz x0, #63, 8f
    mov x19, x0
    bl file_name
    mov x22, x0
    ldg x0, opt_confirm_delete
    cbz x0, 2f
    cstr x0, "Delete File"
    mov x1, x22
    cstr x2, "Delete this file?"
    mov x3, x21
    bl message_box
    cmp x0, #2
    b.eq 8f
    cbnz x0, 2f
    cmp x21, #1
    b.eq 9f
    b 4f
2:
    mov x0, x22
    mov x1, #0
    dos 0x43
    cbnz x1, 7f
    mov x23, x0
    tbz x23, #0, 3f
    cstr x0, "Delete File"
    mov x1, x22
    cstr x2, "The file is read-only. Delete it anyway?"
    mov x3, x21
    bl message_box
    cmp x0, #2
    b.eq 8f
    cbz x0, 4f
    mov x0, x22
    mov x1, #1
    mov x2, #0x26
    and x2, x23, x2
    dos 0x43
    cbnz x1, 7f
3:
    mov x0, x22
    dos 0x41
    cbz x1, 4f
    mov x24, x0
    mov x0, x22
    mov x1, #1
    mov x2, #0x27
    and x2, x23, x2
    dos 0x43
    mov x0, x24
7:
    mov x1, x22
    bl show_error
    b 8f
4:
    add x19, x19, #1
    b 1b
8:
    bl files_reload
9:
    leave

// x0 = node. Returns x0 = its parent.
node_parent:
    enter
    mov x19, x0
    bl node_ptr
    ldrb w20, [x0, #N_DEPTH]
1:
    cbz x19, 2f
    sub x19, x19, #1
    mov x0, x19
    bl node_ptr
    ldrb w1, [x0, #N_DEPTH]
    cmp w1, w20
    b.hs 1b
2:
    mov x0, x19
    leave

directory_delete:
    enter
    ldg x19, tree_cur
    cbz x19, 9f                 // not the root
    mov x0, x19
    address x1, dest_path
    bl node_path
    cbnz x0, 9f
    cstr x0, "Delete Directory"
    address x1, dest_path
    cstr x2, "Remove this directory?"
    mov x3, #1
    bl message_box
    cbz x0, 9f
    mov x0, x19
    bl node_parent
    mov x20, x0
    address x1, node_path_buffer
    bl node_path
    address x0, node_path_buffer
    dos 0x3b
    cbnz x1, 7f
    address x0, dest_path
    dos 0x3a
    cbnz x1, 6f
    mov x0, x19
    bl node_below
    add x1, x0, #1
    mov x0, x19
    bl tree_remove
    stg x20, tree_cur
    mov x0, x20                 // any subdirectories left?
    bl node_below
    cbnz x0, 8f
    mov x0, x20
    bl node_ptr
    ldrb w1, [x0, #N_FLAGS]
    and w1, w1, #~(NF_SUB | NF_OPEN)
    strb w1, [x0, #N_FLAGS]
    b 8f
6:
    mov x21, x0
    address x0, dest_path
    dos 0x3b
    mov x0, x21
7:
    address x1, dest_path
    bl show_error
    b 9f
8:
    bl get_cwd
    bl files_load
9:
    leave

// x0 = a new name. Returns x0 = 1 when it can name a file here.
plain_name:
    ldrb w1, [x0]
    cbz w1, 2f
1:
    ldrb w1, [x0], #1
    cbz w1, 3f
    cmp w1, #'\\'
    b.eq 2f
    cmp w1, #'/'
    b.eq 2f
    cmp w1, #':'
    b.eq 2f
    cmp w1, #'*'
    b.eq 2f
    cmp w1, #'?'
    b.ne 1b
2:
    mov x0, #0
    ret
3:
    mov x0, #1
    ret

// Asks for a new name for x1 under the title x0. Returns x0 = 1 with it in
// dest_field.
ask_new_name:
    enter
    mov x19, x0
    mov x20, x1
    address x21, dest_field
    strb wzr, [x21]
    mov x0, x19
    mov x1, x20
    cstr x2, "New name:"
    mov x3, x21
    mov x4, #PATH_MAX
    bl input_box
    cbz x0, 9f
    mov x0, x21
    bl trim_field
    ldrb w0, [x21]
    cbz w0, 8f
    mov x0, x21
    bl plain_name
    cbnz x0, 7f
    cstr x0, "Give a name without a drive, path, * or ?."
    bl show_notice
8:
    mov x0, #0
    leave
7:
    mov x0, #1
9:
    leave

cmd_rename:
    enter
    ldg x0, focus
    cmp x0, #F_PROGS
    b.eq 9f
    cmp x0, #F_TREE
    b.eq 5f
    bl target_count
    cbz x0, 9f
    mov x19, #0
    address x23, renamed
    strb wzr, [x23]
1:
    mov x0, x19
    bl target_next
    tbnz x0, #63, 4f
    mov x19, x0
    bl file_name
    mov x20, x0
    cstr x0, "Rename File"
    mov x1, x20
    bl ask_new_name
    cbz x0, 4f
    mov x0, x20
    address x1, dest_field
    dos 0x56
    cbz x1, 2f
    address x1, dest_field
    bl show_error
    b 4f
2:
    address x0, dest_field
    mov x1, x23
    bl strcpy
    add x19, x19, #1
    b 1b
4:
    bl files_reload
    ldrb w0, [x23]
    cbz w0, 9f
    mov x0, x23
    bl files_find
    b 9f
5:  // the directory under the tree's bar
    ldg x19, tree_cur
    cbz x19, 9f
    mov x0, x19
    address x1, dest_path
    bl node_path
    cbnz x0, 9f
    mov x0, x19
    bl node_ptr
    add x20, x0, #N_NAME
    cstr x0, "Rename Directory"
    address x1, dest_path
    bl ask_new_name
    cbz x0, 9f
    mov x0, x19
    bl node_parent
    address x1, node_path_buffer
    bl node_path
    address x0, node_path_buffer
    dos 0x3b
    cbnz x1, 6f
    mov x0, x20                 // the old name, relative to the parent
    address x1, dest_field
    dos 0x56
    cbnz x1, 7f
    address x0, dest_field
    dos 0x3b
    cbnz x1, 6f
    b 8f
7:
    mov x21, x0
    address x0, dest_path
    dos 0x3b
    mov x0, x21
6:
    address x1, dest_path
    bl show_error
8:
    bl get_cwd
    bl tree_build
    bl files_load
9:
    leave

// x0 = a name: puts the file cursor on it.
files_find:
    enter
    mov x19, x0
    mov x20, #0
1:
    ldg x0, file_count
    cmp x20, x0
    b.hs 3f
    mov x0, x20
    bl file_name
    mov x1, x19
    bl strcmpi
    cbz x0, 2f
    add x20, x20, #1
    b 1b
2:
    stg x20, file_cur
3:
    leave

cmd_mkdir:
    enter
    address x21, dest_field
    strb wzr, [x21]
    cstr x0, "Create Directory"
    address x1, cwd
    cstr x2, "Name:"
    mov x3, x21
    mov x4, #PATH_MAX
    bl input_box
    cbz x0, 9f
    mov x0, x21
    bl trim_field
    ldrb w0, [x21]
    cbz w0, 9f
    mov x0, x21
    dos 0x39
    cbz x1, 1f
    mov x1, x21
    bl show_error
    b 9f
1:
    mov x0, x21
    bl plain_name
    cbz x0, 2f
    ldg x19, tree_cur
    cbz x19, 2f
    mov x0, x19                 // show the current node's children anew
    bl tree_collapse
    mov x0, x19
    bl tree_expand
    b 9f
2:
    bl tree_build
9:
    leave

cmd_attrib:
    enter
    ldg x0, focus
    cmp x0, #F_PROGS
    b.eq 9f
    mov x0, #0
    bl target_next
    tbnz x0, #63, 9f
    bl file_name
    mov x19, x0
    mov x1, #0
    dos 0x43
    cbnz x1, 8f
    mov x20, x0
    address x21, checks
    ubfx x1, x20, #1, #1        // hidden
    strb w1, [x21]
    ubfx x1, x20, #2, #1        // system
    strb w1, [x21, #1]
    ubfx x1, x20, #5, #1        // archive
    strb w1, [x21, #2]
    and x1, x20, #1             // read only
    strb w1, [x21, #3]
    cstr x0, "Change Attributes"
    bl form_begin
    bl target_label
    mov x1, x0
    mov x0, #FT_TEXT
    bl form_add
    mov x0, #FT_CHECK
    cstr x1, "Hidden (h)"
    mov x2, x21
    mov x3, #'h'
    bl form_add
    mov x0, #FT_CHECK
    cstr x1, "System (s)"
    add x2, x21, #1
    mov x3, #'s'
    bl form_add
    mov x0, #FT_CHECK
    cstr x1, "Archive (a)"
    add x2, x21, #2
    mov x3, #'a'
    bl form_add
    mov x0, #FT_CHECK
    cstr x1, "Read only (r)"
    add x2, x21, #3
    mov x3, #'r'
    bl form_add
    bl form_run
    cbz x0, 9f
    ldrb w22, [x21, #3]
    ldrb w1, [x21]
    orr w22, w22, w1, lsl #1
    ldrb w1, [x21, #1]
    orr w22, w22, w1, lsl #2
    ldrb w1, [x21, #2]
    orr w22, w22, w1, lsl #5
    mov x23, #0
1:
    mov x0, x23
    bl target_next
    tbnz x0, #63, 3f
    mov x23, x0
    bl file_name
    mov x19, x0
    mov x1, #1
    mov x2, x22                 // never the directory or label bit
    dos 0x43
    cbnz x1, 2f
    add x23, x23, #1
    b 1b
2:
    mov x1, x19
    bl show_error
3:
    bl files_reload
    b 9f
8:
    mov x1, x19
    bl show_error
9:
    leave

cmd_select_all:
    mov x0, #1
    b files_mark_all
cmd_deselect:
    mov x0, #0
    b files_mark_all

// ---------------------------------------------------------------------------
cmd_confirmation:
    enter
    address x19, checks
    ldg x0, opt_confirm_delete
    strb w0, [x19]
    ldg x0, opt_confirm_replace
    strb w0, [x19, #1]
    cstr x0, "Confirmation"
    bl form_begin
    mov x0, #FT_CHECK
    cstr x1, "Confirm on Delete (c)"
    mov x2, x19
    mov x3, #'c'
    bl form_add
    mov x0, #FT_CHECK
    cstr x1, "Confirm on Replace (r)"
    add x2, x19, #1
    mov x3, #'r'
    bl form_add
    bl form_run
    cbz x0, 9f
    ldrb w0, [x19]
    stg x0, opt_confirm_delete
    ldrb w0, [x19, #1]
    stg x0, opt_confirm_replace
9:
    leave

cmd_display:
    enter
    address x19, checks
    ldg x0, opt_sort
    strb w0, [x19]
    ldg x0, opt_hidden
    strb w0, [x19, #1]
    address x20, dest_field
    address x0, opt_pattern
    mov x1, x20
    bl strcpy
    cstr x0, "File Display Options"
    bl form_begin
    mov x0, #FT_FIELD
    cstr x1, "Name:"
    mov x2, x20
    mov x3, #59
    bl form_add
    mov x0, #FT_RADIO
    cstr x1, "Sort by Name"
    mov x2, x19
    mov x3, #('n' + (0 << 8))
    bl form_add
    mov x0, #FT_RADIO
    cstr x1, "Sort by Extension"
    mov x2, x19
    mov x3, #('e' + (1 << 8))
    bl form_add
    mov x0, #FT_RADIO
    cstr x1, "Sort by Date"
    mov x2, x19
    mov x3, #('d' + (2 << 8))
    bl form_add
    mov x0, #FT_RADIO
    cstr x1, "Sort by Size"
    mov x2, x19
    mov x3, #('s' + (3 << 8))
    bl form_add
    mov x0, #FT_RADIO
    cstr x1, "Disk order (k)"
    mov x2, x19
    mov x3, #('k' + (4 << 8))
    bl form_add
    mov x0, #FT_CHECK
    cstr x1, "Display hidden/system files (h)"
    add x2, x19, #1
    mov x3, #'h'
    bl form_add
    bl form_run
    cbz x0, 9f
    mov x0, x20
    bl trim_field
    ldrb w0, [x20]
    cbnz w0, 1f
    cstr x0, "*.*"
    mov x1, x20
    bl strcpy
1:
    mov x0, x20                 // a name pattern only
2:
    ldrb w1, [x0], #1
    cbz w1, 3f
    cmp w1, #'\\'
    b.eq 8f
    cmp w1, #'/'
    b.eq 8f
    cmp w1, #':'
    b.ne 2b
8:
    cstr x0, "Give a name pattern without a drive or path."
    bl show_notice
    b 9f
3:
    mov x0, x20
    address x1, opt_pattern
    bl strcpy
    ldrb w0, [x19]
    stg x0, opt_sort
    ldrb w0, [x19, #1]
    ldg x21, opt_hidden
    stg x0, opt_hidden
    cmp x0, x21
    b.eq 4f
    bl tree_build
4:
    bl files_reload
9:
    leave

cmd_information:
    enter
    address x19, info_text
    mov x0, x19
    cstr x1, "File: "
    bl append
    mov x20, x0
    bl current_file
    mov x21, x0
    mov x0, x20
    cbz x21, 2f
    mov x1, x21
    bl append
    mov x20, x0
    mov x0, x21
    mov x1, #0
    dos 0x43
    mov x22, x0
    mov x23, x1
    mov x0, x20
    cstr x1, "\nAttributes: "
    bl append
    cbnz x23, 2f
    mov w1, #'-'
    mov w2, #'R'
    tst x22, #1
    csel w3, w2, w1, ne
    strb w3, [x0], #1
    mov w2, #'H'
    tst x22, #2
    csel w3, w2, w1, ne
    strb w3, [x0], #1
    mov w2, #'S'
    tst x22, #4
    csel w3, w2, w1, ne
    strb w3, [x0], #1
    mov w2, #'A'
    tst x22, #32
    csel w3, w2, w1, ne
    strb w3, [x0], #1
    strb wzr, [x0]
2:
    cstr x1, "\n\nSelected files: "
    bl append
    ldg x1, marked_count
    bl append_number
    mov x20, x0
    mov x21, #0                 // index
    mov x22, #0                 // selected bytes
    mov x23, #0                 // all bytes
3:
    ldg x0, file_count
    cmp x21, x0
    b.hs 4f
    mov x0, x21
    bl file_ptr
    ldr x1, [x0, #FE_BYTES]
    add x23, x23, x1
    ldrb w2, [x0, #FE_MARK]
    cbz w2, 31f
    add x22, x22, x1
31:
    add x21, x21, #1
    b 3b
4:
    mov x0, x20
    cstr x1, ", bytes: "
    bl append
    mov x1, x22
    bl append_commas
    cstr x1, "\nFiles listed: "
    bl append
    ldg x1, file_count
    bl append_number
    cstr x1, ", bytes: "
    bl append
    mov x1, x23
    bl append_commas
    mov x20, x0
    mov x0, #0
    dos 0x36
    cbnz x1, 5f
    mul x21, x0, x3             // size
    mul x22, x0, x2             // free
    mov x0, x20
    cstr x1, "\n\nDisk size: "
    bl append
    mov x1, x21
    bl append_commas
    cstr x1, " bytes\nDisk free: "
    bl append
    mov x1, x22
    bl append_commas
    cstr x1, " bytes"
    bl append
5:
    cstr x0, "Show Information"
    mov x1, x19
    bl info_box
    leave

// ---------------------------------------------------------------------------
// Running and opening files.
// x0 = a command word or 0, x1 = a file in the current directory: cmd_line =
// the command and the file's full path. Returns x0 = 1 if over 255.
file_command:
    enter
    mov x19, x0
    mov x20, x1
    address x0, cwd
    address x2, dest_path
    bl join_checked
    cbnz x0, 8f
    address x21, cmd_line
    mov x0, x21
    cbz x19, 1f
    mov x1, x19
    bl strlen_of
    cmp x1, #128
    b.hi 8f
    mov x0, x21
    mov x1, x19
    bl append
    mov w1, #' '
    strb w1, [x0], #1
    strb wzr, [x0]
1:
    mov x22, x0
    address x0, dest_path
    mov x1, #' '
    bl string_has
    mov x23, x0                 // quotes needed
    address x0, dest_path
    bl strlen
    sub x1, x22, x21
    add x0, x0, x1
    add x0, x0, x23, lsl #1
    cmp x0, #PATH_MAX
    b.hi 8f
    mov x0, x22
    mov w1, #'"'
    cbz x23, 2f
    strb w1, [x0], #1
2:
    address x1, dest_path
    bl append
    mov w1, #'"'
    cbz x23, 3f
    strb w1, [x0], #1
3:
    strb wzr, [x0]
    mov x0, #0
    leave
8:
    cstr x0, "The command line would be too long."
    bl show_notice
    mov x0, #1
    leave

// x1 = string: returns x1 = its length, keeping x0.
strlen_of:
    mov x2, x1
1:
    ldrb w3, [x2], #1
    cbnz w3, 1b
    sub x1, x2, x1
    sub x1, x1, #1
    ret

// x0 = string, x1 = character: returns x0 = 1 if it holds it.
string_has:
    ldrb w2, [x0], #1
    cbz w2, 1f
    cmp w2, w1
    b.ne string_has
    mov x0, #1
    ret
1:
    mov x0, #0
    ret

cmd_open:
    enter
    ldg x0, focus
    cmp x0, #F_PROGS
    b.eq 8f
    bl current_file
    cbz x0, 9f
    mov x19, x0
    bl extension
    mov x20, x0
    cstr x1, "EXE"
    bl strcmpi
    cbz x0, 1f
    mov x0, x20
    cstr x1, "BAT"
    bl strcmpi
    cbz x0, 1f
    mov x0, x20
    bl association
    cbz x0, 2f
    mov x1, x19
    bl file_command
    b 11f
1:
    mov x0, #0
    mov x1, x19
    bl file_command
11:
    cbnz x0, 9f
    address x0, cmd_line
    bl run_line
    b 9f
2:
    mov x0, x19
    bl view_file
    b 9f
8:
    bl program_open
9:
    leave

cmd_print:
    enter
    bl current_file
    cbz x0, 9f
    mov x1, x0
    cstr x0, "PRINT"
    bl file_command
    cbnz x0, 9f
    address x0, cmd_line
    bl run_line
9:
    leave

cmd_view:
    frame
    bl current_file
    cbz x0, 1f
    bl view_file
1:
    unframe

cmd_run:
    enter
    address x19, run_field
    strb wzr, [x19]
    cstr x0, "Run"
    mov x1, #0
    cstr x2, "Command Line"
    mov x3, x19
    mov x4, #PATH_MAX
    bl input_box
    cbz x0, 9f
    mov x0, x19
    bl trim_field
    ldrb w0, [x19]
    cbz w0, 9f
    mov x0, x19
    bl run_line
9:
    leave

// ---------------------------------------------------------------------------
// The viewer. Lines are found by reading forward; every v_stride'th line's
// offset is kept, and the table thinned when it fills.
.equ V_WINDOW, 4096
.equ V_MARKS, 4096
.equ V_ROWS, 23

// x0 = offset below the size. Returns x0 = the byte there.
view_byte:
    enter
    mov x19, x0
    ldg x1, v_start
    ldg x2, v_length
    sub x3, x19, x1
    cmp x3, x2
    b.lo 2f
    and x20, x19, #~(V_WINDOW - 1)
    stg x20, v_start
    stg xzr, v_length
    ldg x0, v_handle
    mov x1, x20
    mov x2, #0
    dos 0x42
    cbnz x1, 8f
    ldg x0, v_handle
    address x1, v_window
    mov x2, #V_WINDOW
    dos 0x3f
    cbnz x1, 8f
    stg x0, v_length
    sub x3, x19, x20
    cmp x3, x0
    b.hs 9f
2:
    address x0, v_window
    ldrb w0, [x0, x3]
    leave
8:
    stg x0, v_error
9:
    mov x0, #10
    leave

// x0 = a line's offset, x1 = screen row or -1 to only look. Returns x0 = the
// next line's offset.
view_line:
    enter
    mov x19, x0                 // offset
    mov x20, x1                 // row
    mov x21, #0                 // column
    ldg x22, v_size
1:
    cmp x19, x22
    b.hs 9f
    cmp x21, #COLS
    b.hs 7f
    mov x0, x19
    bl view_byte
    add x19, x19, #1
    cmp x0, #10
    b.eq 9f
    cmp x0, #13
    b.eq 1b
    cmp x0, #9
    b.ne 3f
    orr x23, x21, #7
    add x23, x23, #1
    mov x0, #COLS
    cmp x23, x0
    csel x23, x0, x23, hi
2:
    mov x2, #' '
    bl 8f
    add x21, x21, #1
    cmp x21, x23
    b.lo 2b
    b 1b
3:
    mov x2, x0
    sub x1, x0, #32
    cmp x1, #94
    mov x3, #'.'
    csel x2, x2, x3, ls
    bl 8f
    add x21, x21, #1
    b 1b
7:  // A full row takes the line end that follows it.
    mov x0, x19
    bl view_byte
    cmp x0, #13
    b.ne 71f
    add x19, x19, #1
    cmp x19, x22
    b.hs 9f
    mov x0, x19
    bl view_byte
71:
    cmp x0, #10
    cinc x19, x19, eq
9:
    mov x0, x19
    leave
8:  // x2 = character at (row x20, column x21)
    stp x29, x30, [sp, #-16]!
    tbnz x20, #63, 81f
    mov x0, x20
    mov x1, x21
    mov x3, #A_TEXT
    bl scr_put
81:
    ldp x29, x30, [sp], #16
    ret

// x0 = line number. Returns x0 = its offset, or -1 past the end.
view_offset:
    enter
    mov x19, x0
    address x20, v_marks
1:
    ldg x0, v_scan_line
    cmp x0, x19
    b.hs 4f
    ldg x0, v_scan_off
    ldg x1, v_size
    cmp x0, x1
    b.hs 8f
    mov x1, #-1
    bl view_line
    stg x0, v_scan_off
    mov x21, x0
    ldg x0, v_scan_line
    add x0, x0, #1
    stg x0, v_scan_line
    ldg x1, v_stride
    udiv x2, x0, x1
    msub x3, x2, x1, x0
    cbnz x3, 1b
    cmp x2, #V_MARKS
    b.lo 3f
    mov x3, #0                  // full: keep every other one
2:
    add x4, x3, x3
    ldr x5, [x20, x4, lsl #3]
    str x5, [x20, x3, lsl #3]
    add x3, x3, #1
    cmp x3, #V_MARKS / 2
    b.lo 2b
    lsl x1, x1, #1
    stg x1, v_stride
    lsr x2, x2, #1
3:
    str x21, [x20, x2, lsl #3]
    b 1b
4:
    ldg x1, v_stride
    udiv x2, x19, x1
    msub x22, x2, x1, x19       // lines to walk
    ldr x21, [x20, x2, lsl #3]
5:
    cbz x22, 6f
    mov x0, x21
    mov x1, #-1
    bl view_line
    mov x21, x0
    sub x22, x22, #1
    b 5b
6:
    ldg x0, v_size
    cmp x21, x0
    b.hs 8f
    mov x0, x21
    leave
8:
    mov x0, #-1
    leave

// x0 = the wanted top line. Returns x0 = it, held to the file's end.
view_clamp:
    enter
    mov x19, x0
    cmp x19, #0
    csel x19, xzr, x19, lt
    ldg x0, v_hex
    cbnz x0, 2f
    add x0, x19, #V_ROWS - 1
    bl view_offset
    tbz x0, #63, 9f
    ldg x20, v_scan_line        // the number of lines
    b 3f
2:
    ldg x20, v_size
    add x20, x20, #15
    lsr x20, x20, #4
3:
    sub x0, x20, #V_ROWS
    cmp x0, #0
    csel x0, x0, xzr, gt
    cmp x19, x0
    csel x19, x0, x19, gt
9:
    mov x0, x19
    leave

// x0 = value (nibble). Returns w0 = its digit.
hex_digit:
    and w0, w0, #15
    add w1, w0, #'0'
    add w2, w0, #'A' - 10
    cmp w0, #10
    csel w0, w1, w2, lo
    ret

// x0 = row, x1 = offset: one line of the hex view.
view_hex_line:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:
    mov x0, #7
    sub x0, x0, x21
    lsl x0, x0, #2
    lsr x0, x20, x0
    bl hex_digit
    mov x2, x0
    mov x0, x19
    mov x1, x21
    mov x3, #A_TEXT
    bl scr_put
    add x21, x21, #1
    cmp x21, #8
    b.lo 1b
    mov x21, #0
2:
    add x22, x20, x21
    ldg x0, v_size
    cmp x22, x0
    b.hs 9f
    mov x0, x22
    bl view_byte
    mov x23, x0
    lsr x0, x23, #4
    bl hex_digit
    mov x2, x0
    mov x0, x19
    add x1, x21, x21, lsl #1
    add x1, x1, #10
    mov x3, #A_TEXT
    bl scr_put
    mov x0, x23
    bl hex_digit
    mov x2, x0
    mov x0, x19
    add x1, x21, x21, lsl #1
    add x1, x1, #11
    mov x3, #A_TEXT
    bl scr_put
    sub x1, x23, #32
    mov x2, #'.'
    cmp x1, #94
    csel x2, x23, x2, ls
    mov x0, x19
    add x1, x21, #60
    mov x3, #A_TEXT
    bl scr_put
    add x21, x21, #1
    cmp x21, #16
    b.lo 2b
9:
    leave

view_draw:
    enter
    bl scr_clear
    mov x0, #0
    mov x1, #0
    mov x2, #COLS
    mov x3, #' '
    mov x4, #A_SEL
    bl scr_fill
    mov x0, #0
    mov x1, #1
    mov x2, #78
    ldg x3, v_name
    mov x4, #A_SEL
    bl scr_tail
    mov x0, #24
    mov x1, #0
    mov x2, #COLS
    cstr x3, "Up/Down  PgUp/PgDn  Home/End  H=Hex/Text  Esc=Return"
    mov x4, #A_TITLE
    bl scr_padded
    ldg x20, v_top
    mov x19, #0                 // row
    ldg x0, v_hex
    cbnz x0, 4f
    mov x0, x20
    bl view_offset
    mov x21, x0
1:
    tbnz x21, #63, 9f
    cmp x19, #V_ROWS
    b.hs 9f
    ldg x0, v_size
    cmp x21, x0
    b.hs 9f
    mov x0, x21
    add x1, x19, #1
    bl view_line
    mov x21, x0
    add x19, x19, #1
    b 1b
4:
    cmp x19, #V_ROWS
    b.hs 9f
    add x1, x20, x19
    lsl x1, x1, #4
    ldg x0, v_size
    cmp x1, x0
    b.hs 9f
    add x0, x19, #1
    bl view_hex_line
    add x19, x19, #1
    b 4b
9:
    mov x0, #24
    mov x1, #0
    bl cursor_set
    leave

// x0 = file name.
view_file:
    enter
    mov x19, x0
    stg x0, v_name
    mov x1, #0
    dos 0x3d
    cbnz x1, 8f
    stg x0, v_handle
    mov x1, #0
    mov x2, #2
    dos 0x42
    cbnz x1, 7f
    stg x0, v_size
    stg xzr, v_length
    stg xzr, v_error
    stg xzr, v_top
    stg xzr, v_hex
    stg xzr, v_scan_line
    stg xzr, v_scan_off
    seti v_stride, 16
    address x0, v_marks
    str xzr, [x0]
1:
    bl view_draw
    ldg x0, v_error
    cbnz x0, 6f
    bl present
    bl getkey
    mov x20, x0
    cmp x20, #K_ESC
    b.eq 5f
    cmp x20, #K_F3
    b.eq 5f
    ldg x21, v_top
    cmp x20, #K_UP
    b.ne 2f
    sub x0, x21, #1
    b 4f
2:
    cmp x20, #K_DOWN
    b.ne 21f
    add x0, x21, #1
    b 4f
21:
    cmp x20, #K_PGUP
    b.ne 22f
    sub x0, x21, #V_ROWS
    b 4f
22:
    cmp x20, #K_PGDN
    b.ne 23f
    add x0, x21, #V_ROWS
    b 4f
23:
    cmp x20, #K_HOME
    b.ne 24f
    mov x0, #0
    b 4f
24:
    cmp x20, #K_END
    b.ne 25f
    mov x0, #1
    lsl x0, x0, #60             // held to the end below
    b 4f
25:
    orr x0, x20, #32
    cmp x0, #'h'
    b.ne 1b
    ldg x0, v_hex
    eor x22, x0, #1
    mov x23, #0                 // text starts at the top again
    cbz x22, 26f
    mov x0, x21
    bl view_offset              // hex starts at the same place
    tbnz x0, #63, 26f
    lsr x23, x0, #4
26:
    stg x22, v_hex
    mov x0, x23
4:
    bl view_clamp
    stg x0, v_top
    b 1b
5:
    ldg x0, v_handle
    dos 0x3e
    leave
6:
    ldg x20, v_error
    ldg x0, v_handle
    dos 0x3e
    mov x0, x20
    mov x1, x19
    bl show_error
    leave
7:
    mov x20, x0
    ldg x0, v_handle
    dos 0x3e
    mov x0, x20
8:
    mov x1, x19
    bl show_error
    leave

buffer dest_field, PATHBUF
buffer dest_path, PATHBUF
buffer temp_path, PATHBUF + 16
buffer renamed, PATHBUF
buffer run_field, PATHBUF
buffer cmd_line, PATHBUF
buffer true_source, 128
buffer true_dest, 128
buffer label_text, 40
buffer checks, 8
buffer info_text, 800
buffer v_window, V_WINDOW
buffer v_marks, V_MARKS * 8
var v_handle
var v_name
var v_size
var v_start
var v_length
var v_error
var v_top
var v_hex
var v_scan_line
var v_scan_off
var v_stride
