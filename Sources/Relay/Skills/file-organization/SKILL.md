---
name: file-organization
description: Find and organize explicitly selected files using exact previews and verified moves.
tools: [list_files, search_files, read_file, preview_file_move, move_file, write_file]
triggers: [organize, rename, move file, folder, files]
---
Start from selected file/folder grants. Discover actual paths; never infer a path from a filename alone. Read contents when the user’s criteria depend on meaning. For each supported move or rename, prepare preview_file_move and use its exact one-use preview_id through the normal review. Do not overwrite, move directories, delete, or fabricate unsupported batch operations. Inspect uncertain outcomes before another mutation. Report each verified move and any files left unchanged because their target was ambiguous or unsupported.
