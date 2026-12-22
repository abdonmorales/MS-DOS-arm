// SPDX-License-Identifier: MIT
// The structural check SCANDISK and DEFRAG share: directories and FAT
// chains, then lost clusters. Include after disktool.inc. The program
// supplies chk_ask (x0 = problem class, returns x0 = 1 to fix it), which is
// called only when chk_quiet is 0; a quiet check never writes.
//
// Every chain is walked once, each cluster gets one owner, so loops and
// cross-links end a walk. Directory chains are claimed before any file's,
// so a cross-link between the two costs the file, not the directory.

// Problem classes.
.equ CL_MEDIA, 0
.equ CL_COPIES, 1
.equ CL_DOTS, 2
.equ CL_ENTRY, 3            // orphaned long-name slots, duplicated entries
.equ CL_CHAIN, 4
.equ CL_SIZE, 5
.equ CL_CROSS, 6
.equ CL_NAME, 7             // reported only
.equ CL_LOST, 8
.equ CL_SURFACE, 9
.equ CL_FSINFO, 10
.equ CL_COUNT, 11

// One item per file or directory that owns clusters.
.equ IT_FIRST, 0            // u32
.equ IT_LEN, 4              // u32 clusters
.equ IT_DIR, 8              // u32 index of its directory in the queue
.equ IT_ENT, 12             // u16 entry index there
.equ IT_ATTR, 14            // u16
.equ IT_SIZE, 16
// The directory queue.
.equ Q_CLUSTER, 0           // u32, 0 = the root
.equ Q_PARENT, 4            // u32, its parent's cluster (0 = the root)
.equ Q_LEN, 8               // u32 clusters in its chain (-1: fixed root)
.equ Q_PATH, 16             // "\A\B\"
.equ Q_PATH_MAX, 240
.equ Q_SIZE, 256
.equ Q_MAX, 16384

.section .text

// Buffers for the check (after dt_setup).
chk_setup:
    enter
    ldg x19, g_maxc
    lsl x0, x19, #2
    bl dt_alloc
    stg x0, g_owner
    mov x0, #IT_SIZE
    mul x0, x0, x19
    add x0, x0, #IT_SIZE
    mov x2, #0xff0000
    cmp x0, x2
    b.hi dt_no_memory
    bl dt_alloc
    stg x0, g_items
    mov x0, x19
    mov x2, #Q_MAX
    cmp x0, x2
    csel x0, x2, x0, hi
    stg x0, g_qmax
    mov x2, #Q_SIZE
    mul x0, x0, x2
    add x0, x0, #Q_SIZE
    bl dt_alloc
    stg x0, g_queue
    mov x0, x19
    bl dt_alloc
    stg x0, g_refs
    leave

chk_reset:
    enter
    ldg x0, g_owner
    ldg x1, g_maxc
    lsl x1, x1, #2
    bl dt_zero
    address x0, chk_counters
    address x1, chk_counters_end
    sub x1, x1, x0
    bl dt_zero
    leave

// x0 = class, x1 = message, with the path in chk_path. Returns x0 = 1 when
// it is to be fixed. Counts the problem.
chk_problem:
    enter
    mov x19, x0
    mov x20, x1
    ldg x2, chk_problems
    add x2, x2, #1
    stg x2, chk_problems
    ldg x2, chk_quiet
    cbnz x2, 2f
    mov x0, x20
    bl puts
    address x0, chk_path
    ldrb w2, [x0]
    cbz w2, 1f
    say ": "
    address x0, chk_path
    bl puts
1:
    bl crlf
    mov x0, x19
    cmp x19, #CL_NAME
    b.eq 2f
    bl chk_ask
    cbz x0, 2f
    ldg x2, chk_fixed
    add x2, x2, #1
    stg x2, chk_fixed
    mov x0, #1
    leave
2:
    ldg x2, chk_left
    add x2, x2, #1
    stg x2, chk_left
    mov x0, #0
    leave

// x0 = queue index. Returns x0 = its record.
chk_queue:
    ldg x9, g_queue
    mov x10, #Q_SIZE
    madd x0, x0, x10, x9
    ret

// chk_path = the directory of queue record x0, plus (x1 >= 0) the name of
// entry x1 of the loaded directory.
chk_set_path:
    enter
    mov x19, x1
    bl chk_queue
    add x0, x0, #Q_PATH
    address x1, chk_path
    bl strcpy
    tbnz x19, #63, 1f
    mov x20, x0
    mov x0, x19
    mov x1, x20
    bl dt_name
1:
    leave

// A failed write ends the program: nothing after it could be trusted.
chk_write_failed:
    bl dt_sync
    address x0, dt_msg_write
    bl puts
    ldg x0, chk_write_code
    b exit
chk_read_failed:
    bl dt_sync
    address x0, dt_msg_read
    bl puts
    ldg x0, chk_read_code
    b exit

chk_flush:
    frame
    bl dt_flush
    cbnz x0, chk_write_failed
    unframe
chk_write_entry:                // x0 = entry index
    frame
    bl dt_dir_write
    cbnz x0, chk_write_failed
    unframe

// x0 = queue index: loads that directory.
chk_load:
    enter
    bl chk_queue
    mov x19, x0
    ldr w0, [x19, #Q_CLUSTER]
    ldrsw x1, [x19, #Q_LEN]
    bl dt_dir_load
    cbnz x1, chk_read_failed
    leave

// x0 = cluster. Returns x0 = 1 if a chain may start (or continue) there.
chk_usable:
    ldg x9, g_maxc
    cmp x0, #2
    b.lo 1f
    cmp x0, x9
    b.hs 1f
    ldg x9, g_fat
    ldr w1, [x9, x0, lsl #2]
    cbz w1, 1f
    mov w2, #0xfff7
    movk w2, #0x0fff, lsl #16
    cmp w1, w2
    b.eq 1f
    mov x0, #1
    ret
1:
    mov x0, #0
    ret

// Claims the chain that starts at x0 (usable and unowned) for owner x1.
// Returns x0 = clusters, x1 = 0 it ends properly / 1 bad link / 2 loop /
// 3 runs into another chain, x2 = last cluster claimed, x3 = where the last
// one points (meaningful for 3).
chk_claim:
    enter
    mov x19, x0                 // cluster
    mov x20, x1                 // owner
    mov x21, #0                 // count
    ldg x22, g_owner
    ldg x23, g_fat
    ldg x24, g_maxc
    mov w25, #0xfff8
    movk w25, #0x0fff, lsl #16
1:
    str w20, [x22, x19, lsl #2]
    add x21, x21, #1
    ldr w26, [x23, x19, lsl #2]
    mov x27, #0
    cmp w26, w25
    b.hs 9f                     // end of chain
    mov x27, #1
    mov x0, x26
    bl chk_usable
    cbz x0, 9f
    ldr w2, [x22, x26, lsl #2]
    mov x27, #2
    cmp w2, w20
    b.eq 9f
    mov x27, #3
    cbnz w2, 9f
    mov x19, x26
    b 1b
9:
    mov x0, x21
    mov x1, x27
    mov x2, x19
    mov x3, x26
    leave

// Adds an item for owner number (chk_nitems + 1): x0 first, x1 length,
// x2 queue index, x3 entry, x4 attributes.
chk_add_item:
    ldg x9, g_items
    ldg x10, chk_nitems
    mov x11, #IT_SIZE
    madd x9, x10, x11, x9
    str w0, [x9, #IT_FIRST]
    str w1, [x9, #IT_LEN]
    str w2, [x9, #IT_DIR]
    strh w3, [x9, #IT_ENT]
    strh w4, [x9, #IT_ATTR]
    add x10, x10, #1
    adrp x9, chk_nitems
    str x10, [x9, :lo12:chk_nitems]
    ret

// Ends a chain at cluster x0.
chk_cut:
    frame
    mov x1, #0xffff
    movk x1, #0x0fff, lsl #16
    bl dt_set
    bl chk_flush
    unframe

// Marks entry x0 of the loaded directory, and its long name, deleted.
chk_delete_entry:
    enter
    mov x19, x0
    address x1, chk_name
    bl dt_lfn_group
    mov x20, x0
1:
    sub x0, x19, x20
    bl dt_ent
    mov w2, #0xe5
    strb w2, [x0]
    sub x0, x19, x20
    bl chk_write_entry
    cbz x20, 2f
    sub x20, x20, #1
    b 1b
2:
    leave

// The whole check. Problems are counted; fixes go through chk_ask.
chk_volume:
    enter
    bl chk_reset
    // Queue record 0: the root.
    mov x0, #0
    bl chk_queue
    mov x19, x0
    str wzr, [x19, #Q_CLUSTER]
    str wzr, [x19, #Q_PARENT]
    mov w2, #-1
    str w2, [x19, #Q_LEN]
    mov w2, #'\\'
    strb w2, [x19, #Q_PATH]
    strb wzr, [x19, #Q_PATH + 1]
    mov x2, #1
    stg x2, chk_nqueue
    ldg x2, g_type
    cmp x2, #32
    b.ne 2f
    // The FAT32 root is a chain of its own.
    address x9, chk_path
    strb wzr, [x9]
    ldg x20, g_root_cluster
    mov x0, x20
    bl chk_usable
    cbz x0, chk_root_bad
    mov x0, x20
    mov x1, #1
    bl chk_claim
    mov x21, x0
    mov x22, x1
    mov x23, x2
    str w21, [x19, #Q_LEN]
    mov x0, x20
    mov x1, x21
    mov x2, #0
    mov x3, #0
    mov x4, #0x16               // never movable
    bl chk_add_item
    cbz x22, 2f
    mov x0, #CL_CHAIN
    address x1, msg_root_chain
    bl chk_problem
    cbz x0, 2f
    mov x0, x23
    bl chk_cut
2:
    // Pass 1: directories, breadth first.
    mov x19, #0
3:
    ldg x2, chk_nqueue
    cmp x19, x2
    b.hs 4f
    mov x0, x19
    bl chk_load
    mov x0, x19
    bl chk_entries
    mov x0, x19
    bl chk_subdirectories
    add x19, x19, #1
    b 3b
4:
    // Pass 2: files.
    mov x19, #0
5:
    ldg x2, chk_nqueue
    cmp x19, x2
    b.hs 6f
    mov x0, x19
    bl chk_load
    mov x0, x19
    bl chk_files
    add x19, x19, #1
    b 5b
6:
    bl chk_lost
    leave
chk_root_bad:
    mov x0, #CL_NAME            // nothing can be fixed without a root
    address x1, msg_root_chain
    bl chk_problem
    leave

// Directory x0 (loaded): "." and "..", names, long-name slots, duplicates.
chk_entries:
    enter
    mov x19, x0
    bl chk_queue
    ldr w25, [x0, #Q_CLUSTER]
    ldr w26, [x0, #Q_PARENT]
    cbz x19, 3f
    // "." names the directory itself, ".." its parent (0 for the root).
    mov x20, #0
1:
    mov x0, x20
    bl dt_ent
    mov x21, x0
    address x22, chk_dot
    cbz x20, 11f
    address x22, chk_dotdot
11:
    mov x2, #0
12:
    ldrb w3, [x21, x2]
    ldrb w4, [x22, x2]
    cmp w3, w4
    b.ne 14f
    add x2, x2, #1
    cmp x2, #11
    b.lo 12b
    mov x0, x21
    bl dt_entry_cluster
    mov x2, x25
    cbz x20, 13f
    mov x2, x26
13:
    cmp x0, x2
    b.eq 2f
    mov x23, x2
    mov x0, x19
    mov x1, #-1
    bl chk_set_path
    mov x0, #CL_DOTS
    address x1, msg_dot_cluster
    bl chk_problem
    cbz x0, 2f
    mov x0, x21
    mov x1, x23
    bl dt_entry_set_cluster
    mov x0, x20
    bl chk_write_entry
    b 2f
14:
    mov x0, x19
    mov x1, #-1
    bl chk_set_path
    ldrb w2, [x21]
    cmp w2, #0xe5
    b.eq 15f
    cbz w2, 15f
    mov x0, #CL_NAME            // a real entry sits there
    address x1, msg_dot_missing
    bl chk_problem
    b 2f
15:
    mov x0, #CL_DOTS
    address x1, msg_dot_missing
    bl chk_problem
    cbz x0, 2f
    mov x0, x21
    mov x1, #32
    bl dt_zero
    mov x2, #0
16:
    ldrb w3, [x22, x2]
    strb w3, [x21, x2]
    add x2, x2, #1
    cmp x2, #11
    b.lo 16b
    mov w2, #0x10
    strb w2, [x21, #11]
    mov x2, x25
    cbz x20, 17f
    mov x2, x26
17:
    mov x0, x21
    mov x1, x2
    bl dt_entry_set_cluster
    mov x0, x20
    bl chk_write_entry
2:
    add x20, x20, #1
    cmp x20, #2
    b.lo 1b
3:
    // Which long-name slots belong to an entry.
    address x0, chk_claimed
    mov x1, #8192
    bl dt_zero
    mov x20, #0
    ldg x21, g_dir_entries
4:
    cmp x20, x21
    b.hs 6f
    mov x0, x20
    bl dt_ent
    ldrb w2, [x0]
    cbz w2, 6f
    bl dt_is_live
    cbz x0, 5f
    mov x0, x20
    address x1, chk_name
    bl dt_lfn_group
    mov x22, x0
41:
    cbz x22, 5f
    sub x2, x20, x22
    address x9, chk_claimed
    lsr x3, x2, #3
    and x2, x2, #7
    ldrb w4, [x9, x3]
    mov w5, #1
    lsl w5, w5, w2
    orr w4, w4, w5
    strb w4, [x9, x3]
    sub x22, x22, #1
    b 41b
5:
    add x20, x20, #1
    b 4b
6:
    stg x20, chk_used_slots     // x20 = the slots before the end mark
    // Entries past the end mark (an interrupted DEFRAG /S can leave some)
    // are unused, but a system that grows the directory could revive them.
    mov x22, x20
    mov x23, #0                 // found any
60:
    ldg x2, g_dir_entries
    cmp x22, x2
    b.hs 601f
    mov x0, x22
    bl dt_ent
    ldrb w2, [x0]
    cbz w2, 602f
    cmp w2, #0xe5
    b.eq 602f
    cbnz x23, 603f
    mov x23, #1
    mov x0, x19
    mov x1, #-1
    bl chk_set_path
    mov x0, #CL_ENTRY
    address x1, msg_past_end
    bl chk_problem
    cbz x0, 601f
    mov x0, x22
    bl dt_ent
603:
    strb wzr, [x0]
    mov x0, x22
    bl chk_write_entry
602:
    add x22, x22, #1
    b 60b
601:
    mov x22, #0                 // slot
    mov x23, #0                 // orphans
61:
    cmp x22, x20
    b.hs 7f
    mov x0, x22
    bl chk_is_orphan
    add x23, x23, x0
    add x22, x22, #1
    b 61b
7:
    cbz x23, 8f
    mov x0, x19
    mov x1, #-1
    bl chk_set_path
    mov x0, #CL_ENTRY
    address x1, msg_orphan
    bl chk_problem
    cbz x0, 8f
    mov x22, #0
71:
    cmp x22, x20
    b.hs 8f
    mov x0, x22
    bl chk_is_orphan
    cbz x0, 72f
    mov x0, x22
    bl dt_ent
    mov w2, #0xe5
    strb w2, [x0]
    mov x0, x22
    bl chk_write_entry
72:
    add x22, x22, #1
    b 71b
8:
    // Names, and entries that appear twice.
    mov x20, #0
9:
    ldg x2, chk_used_slots
    cmp x20, x2
    b.hs 99f
    mov x0, x20
    bl dt_ent
    mov x21, x0
    bl dt_is_live
    cbz x0, 98f
    ldrb w2, [x21]
    cmp w2, #'.'
    b.eq 98f
    mov x0, x21
    bl chk_bad_name
    cbz x0, 91f
    mov x0, x19
    mov x1, x20
    bl chk_set_path
    ldg x2, chk_minor
    add x2, x2, #1
    stg x2, chk_minor
    mov x0, #CL_NAME
    address x1, msg_name
    bl chk_problem
91:
    mov x22, #0                 // an earlier entry with this name?
92:
    cmp x22, x20
    b.hs 98f
    mov x0, x22
    bl dt_ent
    mov x23, x0
    ldr x2, [x23]
    ldr x3, [x21]
    cmp x2, x3
    b.ne 96f
    ldr w2, [x23, #8]
    ldr w3, [x21, #8]
    and w4, w2, #0x00ffffff
    and w5, w3, #0x00ffffff
    cmp w4, w5
    b.ne 96f
    mov x0, x23
    bl dt_is_live
    cbz x0, 96f
    // Same name: a full copy (an interrupted sort) or a real clash.
    cmp w2, w3
    b.ne 93f
    ldrh w2, [x23, #20]
    ldrh w3, [x21, #20]
    cmp w2, w3
    b.ne 93f
    ldr x2, [x23, #24]          // cluster low word and size
    ldr x3, [x21, #24]
    ubfx x4, x2, #16, #48
    ubfx x5, x3, #16, #48
    cmp x4, x5
    b.ne 93f
    and x2, x2, #0xffff
    and x3, x3, #0xffff
    cmp x2, x3
    b.ne 93f
    mov x0, x19
    mov x1, x20
    bl chk_set_path
    mov x0, #CL_ENTRY
    address x1, msg_twice
    bl chk_problem
    cbz x0, 98f
    // Keep the one that still has its long name.
    mov x0, x22
    address x1, chk_name
    bl dt_lfn_group
    mov x24, x0
    mov x0, x20
    address x1, chk_name
    bl dt_lfn_group
    mov x2, x20
    cbnz x24, 94f
    cbz x0, 94f
    mov x2, x22
94:
    mov x0, x2
    bl chk_delete_entry
    b 98f
93:
    mov x0, x19
    mov x1, x20
    bl chk_set_path
    mov x0, #CL_NAME
    address x1, msg_clash
    bl chk_problem
    b 98f
96:
    add x22, x22, #1
    b 92b
98:
    add x20, x20, #1
    b 9b
99:
    leave

// x0 = slot: 1 if it is a long-name slot no entry claims.
chk_is_orphan:
    enter
    mov x19, x0
    bl dt_ent
    ldrb w2, [x0]
    cmp w2, #0xe5
    b.eq 1f
    ldrb w2, [x0, #11]
    and w2, w2, #0x3f
    cmp w2, #0x0f
    b.ne 1f
    address x9, chk_claimed
    lsr x3, x19, #3
    and x2, x19, #7
    ldrb w4, [x9, x3]
    lsr w4, w4, w2
    tbnz w4, #0, 1f
    mov x0, #1
    leave
1:
    mov x0, #0
    leave

// x0 = entry. Returns x0 = 1 if its 8.3 name holds forbidden bytes.
chk_bad_name:
    mov x1, #0
1:
    ldrb w2, [x0, x1]
    cmp w2, #0x20
    b.hs 2f
    cbnz x1, 9f
    cmp w2, #0x05
    b.eq 4f
    b 9f
2:
    b.ne 3f
    cbz x1, 9f                  // a leading blank
    b 4f
3:
    sub w3, w2, #'a'
    cmp w3, #26
    b.lo 9f
    address x4, chk_forbidden
31:
    ldrb w3, [x4], #1
    cbz w3, 4f
    cmp w3, w2
    b.eq 9f
    b 31b
4:
    add x1, x1, #1
    cmp x1, #11
    b.lo 1b
    mov x0, #0
    ret
9:
    mov x0, #1
    ret

// Directory x0 (loaded): claim its subdirectories and queue them.
chk_subdirectories:
    enter
    mov x19, x0
    mov x20, #0
1:
    ldg x2, g_dir_entries
    cmp x20, x2
    b.hs 9f
    mov x0, x20
    bl dt_ent
    mov x21, x0
    ldrb w2, [x21]
    cbz w2, 9f
    bl dt_is_live
    cbz x0, 8f
    ldrb w2, [x21]
    cmp w2, #'.'
    b.eq 8f
    ldrb w2, [x21, #11]
    tbz w2, #4, 8f
    mov x0, x19
    mov x1, x20
    bl chk_set_path
    mov x0, x21
    bl dt_entry_cluster
    mov x22, x0
    bl chk_usable
    cbz x0, 2f
    ldg x9, g_owner
    ldr w2, [x9, x22, lsl #2]
    cbnz w2, 3f
    ldg x2, chk_nqueue
    ldg x3, g_qmax
    cmp x2, x3
    b.hs chk_too_many
    mov x0, x22
    ldg x1, chk_nitems
    add x1, x1, #1
    bl chk_claim
    mov x23, x0                 // length
    mov x24, x1
    mov x25, x2                 // last
    mov x0, x22
    mov x1, x23
    mov x2, x19
    mov x3, x20
    ldrb w4, [x21, #11]
    bl chk_add_item
    ldg x2, chk_dirs
    add x2, x2, #1
    stg x2, chk_dirs
    ldg x2, chk_dir_clusters
    add x2, x2, x23
    stg x2, chk_dir_clusters
    cbz x24, 4f
    mov x0, #CL_CHAIN
    address x1, msg_chain
    cmp x24, #3
    b.ne 11f
    mov x0, #CL_CROSS
    address x1, msg_cross
11:
    bl chk_problem
    cbz x0, 4f
    mov x0, x25
    bl chk_cut
4:
    ldg x26, chk_nqueue
    mov x0, x19
    bl chk_queue
    ldr w27, [x0, #Q_CLUSTER]
    mov x0, x26
    bl chk_queue
    mov x28, x0
    str w22, [x28, #Q_CLUSTER]
    str w27, [x28, #Q_PARENT]
    str w23, [x28, #Q_LEN]
    address x0, chk_path
    add x1, x28, #Q_PATH
    mov x2, #0
5:
    ldrb w3, [x0, x2]
    cbz w3, 6f
    strb w3, [x1, x2]
    add x2, x2, #1
    cmp x2, #(Q_PATH_MAX - 2)
    b.lo 5b
6:
    mov w3, #'\\'
    strb w3, [x1, x2]
    add x2, x2, #1
    strb wzr, [x1, x2]
    add x26, x26, #1
    stg x26, chk_nqueue
    b 8f
2:
    mov x0, #CL_CHAIN
    address x1, msg_dir_invalid
    bl chk_problem
    b 7f
3:
    mov x0, #CL_CROSS
    address x1, msg_dir_cross
    bl chk_problem
7:
    cbz x0, 8f
    mov x0, x20
    bl chk_delete_entry         // what it held turns up as lost chains
8:
    add x20, x20, #1
    b 1b
9:
    leave
chk_too_many:
    say "Too many directories to check\r\n"
    bl dt_sync
    ldg x0, dt_memory_code
    b exit

// Directory x0 (loaded): every file's chain and size.
chk_files:
    enter
    mov x19, x0
    mov x20, #0
1:
    ldg x2, g_dir_entries
    cmp x20, x2
    b.hs 99f
    mov x0, x20
    bl dt_ent
    mov x21, x0                 // entry
    ldrb w2, [x21]
    cbz w2, 99f
    bl dt_is_live
    cbz x0, 98f
    ldrb w2, [x21, #11]
    tbnz w2, #4, 98f
    mov x0, x19
    mov x1, x20
    bl chk_set_path
    mov x0, x21
    bl dt_entry_cluster
    mov x22, x0                 // first
    mov x23, #0                 // clusters
    mov x27, #0                 // 1: a chain problem is left as it was
    cbz x22, 6f
    bl chk_usable
    cbnz x0, 2f
    mov x0, #CL_CHAIN
    address x1, msg_invalid
    bl chk_problem
    cbz x0, 98f
11:
    mov x0, x21
    mov x1, #0
    bl dt_entry_set_cluster
    str wzr, [x21, #28]
    mov x0, x20
    bl chk_write_entry
    b 98f
2:
    ldg x9, g_owner
    ldr w24, [x9, x22, lsl #2]
    cbz w24, 3f
    // Cross-linked from its first cluster.
    mov x0, #CL_CROSS
    address x1, msg_cross
    bl chk_problem
    cbz x0, 98f
    ldg x0, chk_nitems
    add x0, x0, #1
    mov x1, x22
    mov x2, #0
    bl chk_copy_tail            // x0 = new first, x1 = clusters
    cbz x1, 11b                 // no room: the file ends up empty
    mov x22, x0
    mov x23, x1
    mov x0, x21
    mov x1, x22
    bl dt_entry_set_cluster
    mov x0, x20
    bl chk_write_entry
    b 5f
3:
    mov x0, x22
    ldg x1, chk_nitems
    add x1, x1, #1
    bl chk_claim
    mov x23, x0
    mov x24, x1
    mov x25, x2                 // last
    mov x26, x3                 // where it points
    cbz x24, 5f
    cmp x24, #3
    b.eq 4f
    mov x0, #CL_CHAIN
    address x1, msg_chain
    bl chk_problem
    cbz x0, 42f
    mov x0, x25
    bl chk_cut
    b 5f
4:
    mov x0, #CL_CROSS
    address x1, msg_cross
    bl chk_problem
    cbz x0, 42f
    ldg x0, chk_nitems
    add x0, x0, #1
    mov x1, x26
    mov x2, x25
    bl chk_copy_tail            // links it after x25 itself
    cbnz x1, 41f
    mov x0, x25
    bl chk_cut
    b 5f
41:
    add x23, x23, x1
    b 5f
42:
    mov x27, #1
5:
    mov x0, x22
    mov x1, x23
    mov x2, x19
    mov x3, x20
    ldrb w4, [x21, #11]
    bl chk_add_item
6:
    // The size must fit the chain.
    cbnz x27, 7f
    ldg x24, g_cb
    ldr w25, [x21, #28]
    add x2, x25, x24
    sub x2, x2, #1
    udiv x2, x2, x24
    mul x26, x23, x24           // bytes allocated
    cmp x2, x23
    b.eq 7f
    mov x0, #CL_SIZE
    address x1, msg_size
    bl chk_problem
    cbz x0, 7f
    mov x2, #0xffffffff
    cmp x26, x2
    csel x2, x26, x2, lo
    str w2, [x21, #28]
    mov x0, x20
    bl chk_write_entry
7:
    ldrb w2, [x21, #11]
    address x9, chk_user_files
    tbz w2, #1, 8f
    address x9, chk_hidden_files
8:
    ldr x2, [x9]
    add x2, x2, #1
    str x2, [x9]
    ldr x2, [x9, #8]
    add x2, x2, x23
    str x2, [x9, #8]
98:
    add x20, x20, #1
    b 1b
99:
    leave

// Copies a shared tail for the second file: x0 = its owner number, x1 = the
// first shared cluster, x2 = cluster to link the copy after (0: none). The
// data and the new chain are written before anything points at them.
// Returns x0 = first new cluster, x1 = clusters (0: no room or unreadable).
chk_copy_tail:
    enter
    mov x19, x0                 // owner
    mov x20, x1                 // source
    mov x21, x2                 // link after
    // Length of the shared tail: at most its owner's claimed length.
    ldg x9, g_owner
    ldr w2, [x9, x20, lsl #2]
    ldg x9, g_items
    sub x2, x2, #1
    mov x3, #IT_SIZE
    madd x9, x2, x3, x9
    ldr w26, [x9, #IT_LEN]
    mov x22, x20
    mov x23, #0                 // clusters in the tail
1:
    cmp x23, x26
    b.hs 2f
    mov x0, x22
    bl chk_usable
    cbz x0, 2f
    add x23, x23, #1
    mov x0, x22
    bl dt_get
    mov x22, x0
    b 1b
2:
    cbz x23, 9f
    mov x22, #2                 // count the free clusters
    mov x24, #0
3:
    ldg x2, g_maxc
    cmp x22, x2
    b.hs 4f
    mov x0, x22
    bl chk_is_free
    add x24, x24, x0
    add x22, x22, #1
    b 3b
4:
    cmp x24, x23
    b.lo 9f
    mov x22, #2                 // next candidate
    mov x24, #0                 // first new
    mov x25, #0                 // previous new
    mov x26, #0                 // copied
    mov x27, x20                // source
5:
    cmp x26, x23
    b.hs 7f
    mov x0, x22
    bl chk_is_free
    cbnz x0, 6f
    add x22, x22, #1
    b 5b
6:
    mov x0, x27
    bl dt_cluster_sector
    ldg x1, g_spc
    ldg x2, g_io
    bl dt_read
    cbnz x0, 8f
    mov x0, x22
    bl dt_cluster_sector
    ldg x1, g_spc
    ldg x2, g_io
    bl dt_write
    cbnz x0, chk_write_failed
    ldg x9, g_owner
    str w19, [x9, x22, lsl #2]
    mov x0, x22
    mov x1, #0xffff
    movk x1, #0x0fff, lsl #16
    bl dt_set
    cbnz x25, 61f
    mov x24, x22
    b 62f
61:
    mov x0, x25
    mov x1, x22
    bl dt_set
62:
    mov x25, x22
    mov x0, x27
    bl dt_get
    mov x27, x0
    add x26, x26, #1
    add x22, x22, #1
    b 5b
7:
    bl chk_flush
    cbz x21, 71f
    mov x0, x21
    mov x1, x24
    bl dt_set
    bl chk_flush
71:
    mov x0, x24
    mov x1, x23
    leave
8:
    // Unreadable: give the new clusters back.
    mov x22, x24
81:
    cbz x26, 9f
    mov x0, x22
    bl dt_get
    mov x27, x0
    mov x0, x22
    mov x1, #0
    bl dt_set
    ldg x9, g_owner
    str wzr, [x9, x22, lsl #2]
    mov x22, x27
    sub x26, x26, #1
    b 81b
9:
    mov x0, #0
    mov x1, #0
    leave

// x0 = cluster: 1 if free and unowned.
chk_is_free:
    ldg x9, g_fat
    ldr w1, [x9, x0, lsl #2]
    cbnz w1, 1f
    ldg x9, g_owner
    ldr w1, [x9, x0, lsl #2]
    cbnz w1, 1f
    mov x0, #1
    ret
1:
    mov x0, #0
    ret

// x0 = cluster: 1 if allocated in the FAT but in no chain.
chk_is_lost:
    enter
    mov x19, x0
    bl chk_usable
    cbz x0, 1f
    ldg x9, g_owner
    ldr w2, [x9, x19, lsl #2]
    cbnz w2, 1f
    mov x0, #1
    leave
1:
    mov x0, #0
    leave

// Lost clusters: reported, then recovered as \FILEnnnn.CHK or freed
// (chk_nosave).
chk_lost:
    enter
    ldg x19, g_maxc
    ldg x20, g_refs
    mov x0, x20
    mov x1, x19
    bl dt_zero
    mov x21, #2
    mov x22, #0                 // lost clusters
1:
    cmp x21, x19
    b.hs 3f
    mov x0, x21
    bl chk_is_lost
    cbz x0, 2f
    add x22, x22, #1
    mov x0, x21
    bl dt_get
    mov x23, x0
    bl chk_is_lost
    cbz x0, 2f
    cmp x23, x21
    b.eq 2f
    mov w2, #1
    strb w2, [x20, x23]
2:
    add x21, x21, #1
    b 1b
3:
    stg x22, chk_lost_clusters
    cbz x22, 99f
    mov x21, #2
    mov x23, #0                 // chains
4:
    cmp x21, x19
    b.hs 5f
    mov x0, x21
    bl chk_is_lost
    cbz x0, 41f
    ldrb w2, [x20, x21]
    cbnz w2, 41f
    add x23, x23, #1
41:
    add x21, x21, #1
    b 4b
5:
    cbnz x23, 51f
    mov x23, #1                 // only rings
51:
    stg x23, chk_lost_chains
    ldg x2, chk_quiet
    cbnz x2, 6f
    mov x0, x22
    mov x1, #0
    bl put_dec
    say " lost cluster(s) in "
    mov x0, x23
    mov x1, #0
    bl put_dec
    say " chain(s)\r\n"
6:
    address x9, chk_path
    strb wzr, [x9]
    mov x0, #CL_LOST
    address x1, msg_lost
    bl chk_problem
    cbz x0, 99f
    ldg x2, chk_nosave
    cbz x2, 8f
    mov x21, #2
7:
    cmp x21, x19
    b.hs 71f
    mov x0, x21
    bl chk_is_lost
    cbz x0, 72f
    mov x0, x21
    mov x1, #0
    bl dt_set
72:
    add x21, x21, #1
    b 7b
71:
    bl chk_flush
    stg xzr, chk_lost_clusters
    b 99f
8:
    // Heads first, then whatever is left (rings).
    mov x24, #0                 // pass
    mov x25, #0                 // next file number
81:
    mov x21, #2
82:
    cmp x21, x19
    b.hs 84f
    mov x0, x21
    bl chk_is_lost
    cbz x0, 83f
    cbnz x24, 821f
    ldrb w2, [x20, x21]
    cbnz w2, 83f
821:
    mov x0, x21
    ldg x1, chk_nitems
    add x1, x1, #1
    bl chk_claim
    mov x26, x0                 // clusters
    mov x27, x2                 // last
    mov x28, x1
    mov x0, x21
    mov x1, x26
    mov x2, #0
    mov x3, #0
    mov x4, #0x20
    bl chk_add_item
    cbz x28, 822f
    mov x0, x27
    bl chk_cut
822:
    mov x0, x21
    mov x1, x26
    mov x2, x25
    bl chk_save_chain
    tbnz x0, #63, 85f
    add x25, x0, #1
    ldg x2, chk_saved
    add x2, x2, #1
    stg x2, chk_saved
    ldg x2, chk_lost_clusters
    sub x2, x2, x26
    stg x2, chk_lost_clusters
    ldg x2, chk_user_files
    add x2, x2, #1
    stg x2, chk_user_files
    ldg x2, chk_user_clusters
    add x2, x2, x26
    stg x2, chk_user_clusters
83:
    add x21, x21, #1
    b 82b
84:
    add x24, x24, #1
    cmp x24, #2
    b.lo 81b
    b 99f
85:
    say "The root directory is full: some lost chains were not saved\r\n"
    ldg x2, chk_fixed
    sub x2, x2, #1
    stg x2, chk_fixed
    ldg x2, chk_left
    add x2, x2, #1
    stg x2, chk_left
99:
    leave

// Makes \FILEnnnn.CHK for the chain at x0 (x1 clusters), numbering from x2.
// Returns x0 = the number used, or -1 when the root is full.
chk_save_chain:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #0
    bl chk_load
    // A free slot.
1:
    mov x22, #0
2:
    ldg x2, g_dir_entries
    cmp x22, x2
    b.hs 3f
    mov x0, x22
    bl dt_ent
    ldrb w2, [x0]
    cbz w2, 4f
    cmp w2, #0xe5
    b.eq 4f
    add x22, x22, #1
    b 2b
3:
    // Full. Only a FAT32 root can grow.
    ldg x2, g_type
    cmp x2, #32
    b.ne 9f
    bl chk_extend_root
    cbnz x0, 9f
    mov x0, #0
    bl chk_load
    b 1b
4:
    // A number whose name is not taken.
    mov x2, #10000
    cmp x21, x2
    b.hs 9f
    address x23, chk_file
    mov x3, x21
    mov x4, #7
    mov x6, #10
5:
    udiv x7, x3, x6
    msub x5, x7, x6, x3
    add w5, w5, #'0'
    strb w5, [x23, x4]
    mov x3, x7
    sub x4, x4, #1
    cmp x4, #4
    b.hs 5b
    mov x0, x23
    bl dt_find
    tbnz x0, #63, 6f
    add x21, x21, #1
    b 4b
6:
    mov x0, x22
    bl dt_ent
    mov x24, x0
    mov x1, #32
    bl dt_zero
    mov x2, #0
7:
    ldrb w3, [x23, x2]
    cmp w3, #'.'
    b.eq 71f
    strb w3, [x24, x2]
    add x2, x2, #1
    cmp x2, #8
    b.lo 7b
71:
    mov w2, #'C'
    strb w2, [x24, #8]
    mov w2, #'H'
    strb w2, [x24, #9]
    mov w2, #'K'
    strb w2, [x24, #10]
    mov w2, #0x20
    strb w2, [x24, #11]
    dos 0x2a                    // x0 year, x2 month, x3 day
    sub x0, x0, #1980
    lsl x0, x0, #9
    orr x0, x0, x2, lsl #5
    orr x0, x0, x3
    strh w0, [x24, #16]
    strh w0, [x24, #18]
    strh w0, [x24, #24]
    dos 0x2c                    // x0 hour, x2 minute, x3 second
    lsl x0, x0, #11
    orr x0, x0, x2, lsl #5
    orr x0, x0, x3, lsr #1
    strh w0, [x24, #14]
    strh w0, [x24, #22]
    mov x0, x24
    mov x1, x19
    bl dt_entry_set_cluster
    ldg x2, g_cb
    mul x2, x2, x20
    mov x3, #0xffffffff
    cmp x2, x3
    csel x2, x2, x3, lo
    str w2, [x24, #28]
    mov x0, x22
    bl chk_write_entry
    mov x0, x21
    leave
9:
    mov x0, #-1
    leave

// One more (zeroed) cluster for the FAT32 root. Returns x0 = 0 / 1.
chk_extend_root:
    enter
    mov x19, #2
1:
    ldg x2, g_maxc
    cmp x19, x2
    b.hs 9f
    mov x0, x19
    bl chk_is_free
    cbnz x0, 2f
    add x19, x19, #1
    b 1b
2:
    mov x0, #0
    bl chk_queue
    mov x20, x0
    ldr w21, [x20, #Q_LEN]
    ldg x22, g_root_cluster
    sub x23, x21, #1
3:
    cbz x23, 4f
    mov x0, x22
    bl dt_get
    mov x22, x0
    sub x23, x23, #1
    b 3b
4:
    ldg x0, g_io
    ldg x1, g_cb
    bl dt_zero
    mov x0, x19
    bl dt_cluster_sector
    ldg x1, g_spc
    ldg x2, g_io
    bl dt_write
    cbnz x0, chk_write_failed
    mov x0, x19
    mov x1, #0xffff
    movk x1, #0x0fff, lsl #16
    bl dt_set
    bl chk_flush
    mov x0, x22
    mov x1, x19
    bl dt_set
    bl chk_flush
    ldg x9, g_owner
    mov w2, #1
    str w2, [x9, x19, lsl #2]
    add x21, x21, #1
    str w21, [x20, #Q_LEN]
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// After a quiet chk_volume, on drive letter x0: is any file open? DOS keeps
// no table a program may read, so each file is opened denying all sharing;
// SHARE (built in) refuses when someone has it. Returns x0 = 1 if so.
chk_files_open:
    enter
    address x9, chk_open_path
    strb w0, [x9]
    mov w2, #':'
    strb w2, [x9, #1]
    mov x19, #0                 // directory
1:
    ldg x2, chk_nqueue
    cmp x19, x2
    b.hs 8f
    mov x0, x19
    bl chk_load
    mov x20, #0
2:
    ldg x2, g_dir_entries
    cmp x20, x2
    b.hs 6f
    mov x0, x20
    bl dt_ent
    mov x21, x0
    ldrb w2, [x21]
    cbz w2, 6f
    bl dt_is_live
    cbz x0, 5f
    ldrb w2, [x21, #11]
    tbnz w2, #4, 5f
    mov x22, #0                 // 0: long name, 1: the 8.3 alias
3:
    mov x0, x19
    bl chk_queue
    add x0, x0, #Q_PATH
    address x1, chk_open_path
    add x1, x1, #2
    bl strcpy
    mov x23, x0
    cbnz x22, 31f
    mov x0, x20
    mov x1, x23
    bl dt_name
    b 32f
31:
    mov x0, x21
    mov x1, x23
    bl dt_short_name
32:
    address x0, chk_open_path
    mov x1, #0x10               // read, deny everything
    dos 0x3d
    cbnz x1, 33f
    dos 0x3e
    b 34f
33:
    cmp x0, #32
    b.eq 9f
    cmp x0, #4                  // no handle or table entry left
    b.eq 9f
34:
    add x22, x22, #1
    cmp x22, #2
    b.lo 3b
5:
    add x20, x20, #1
    b 2b
6:
    add x19, x19, #1
    b 1b
8:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

.section .rodata
msg_root_chain: .asciz "The root directory's cluster chain is damaged"
msg_dot_cluster: .asciz "Wrong cluster in a \".\" or \"..\" entry of"
msg_dot_missing: .asciz "Missing \".\" or \"..\" entry in"
msg_past_end: .asciz "Entries past the end of the directory"
msg_orphan: .asciz "Orphaned long name entries in"
msg_name: .asciz "Invalid file name"
msg_twice: .asciz "Directory entry appears twice"
msg_clash: .asciz "Duplicate file name"
msg_chain: .asciz "Damaged cluster chain (truncated if fixed)"
msg_cross: .asciz "Cross-linked file (the shared part is copied if fixed)"
msg_dir_invalid: .asciz "Directory with an invalid first cluster (removed if fixed)"
msg_dir_cross: .asciz "Cross-linked directory (removed if fixed)"
msg_invalid: .asciz "Invalid first cluster (file emptied if fixed)"
msg_size: .asciz "Allocation error: the size does not match the clusters of"
msg_lost: .asciz "Lost clusters found (saved as FILEnnnn.CHK or freed if fixed)"
chk_dot: .ascii ".          "
chk_dotdot: .ascii "..         "
chk_forbidden: .asciz "\"*+,./:;<=>?[\\]|"
.section .data
.balign 8
chk_write_code: .quad 2
chk_read_code: .quad 2
chk_file: .asciz "FILE0000.CHK"
.section .bss
.balign 8
g_owner: .skip 8
g_items: .skip 8
g_queue: .skip 8
g_qmax: .skip 8
g_refs: .skip 8
chk_quiet: .skip 8
chk_nosave: .skip 8
chk_counters:
chk_nitems: .skip 8
chk_nqueue: .skip 8
chk_problems: .skip 8
chk_minor: .skip 8              // of those, harmless to DEFRAG
chk_fixed: .skip 8
chk_left: .skip 8
chk_dirs: .skip 8
chk_dir_clusters: .skip 8
chk_user_files: .skip 8
chk_user_clusters: .skip 8
chk_hidden_files: .skip 8
chk_hidden_clusters: .skip 8
chk_lost_clusters: .skip 8
chk_lost_chains: .skip 8
chk_saved: .skip 8
chk_counters_end:
chk_used_slots: .skip 8
chk_claimed: .skip 8192
chk_name: .skip 272
chk_path: .skip 560
chk_open_path: .skip 560
.section .text
