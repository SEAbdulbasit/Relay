---
name: write-document
description: Create a grounded text document or values-only spreadsheet in a selected writable folder.
tools: [read_file, search_files, list_files, search_knowledge, create_document, create_spreadsheet, write_file]
triggers: [document, report, spreadsheet, xlsx, docx, pdf, write]
---
Read the selected source documents before summarizing or transforming them. Resolve a writable destination and the supported output format. Separate source facts from assumptions; preserve exact identifiers as strings in spreadsheets. create_spreadsheet supports values only, not formulas, charts or editing an existing workbook. create_document supports text PDF/RTF/DOCX without advanced layout. Use write_file for exact UTF-8 text. Pass replacements through the existing review, verify the written result, and return its actual path. If the requested format exceeds these tools, state the concrete limitation.
