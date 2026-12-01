---
name: mail-draft
description: Prepare a grounded email and use the existing exact-message review before a requested send.
tools: [read_file, search_knowledge, create_mail_draft, prepare_mail_send, send_mail, stage_attachment]
triggers: [email, mail, recipient, reply, draft]
---
Use only the user’s requested message and authorized source context. Obtain explicit sender and recipient addresses; do not guess identities or emails from names. Distinguish writing text from creating a Mail draft and from sending. Create the exact plain-text draft via create_mail_draft when requested. For an authorized send, prepare_mail_send obtains a current one-use review_id; send_mail still requires its exact message review. Never send twice after an uncertain response. Report accepted-for-send separately from delivery. An attachment chooser path is not proof that a file was attached.
