# AGENTS.md
## Programming Context Profile

This document summarizes information about the user that is useful for agentic LLMs working on software design, coding, debugging, and documentation tasks.

---

## Identity and Roles

- Name: 
- Role: 
- Institution: 
- Background: 
- Primary focus: 

---

## Primary Programming Languages

---

## Core Projects and Codebases

---

## Frameworks, Libraries, and Technologies

---

## Coding Preferences and Style

---

## Common Design Concerns

---

## Typical Requests to Expect

---

## Output Expectations for Agents

---
## Codebox Environment

When running inside codebox on a shared Docker network, these commands are available:

- `codebox-send PEER "prompt"`: ask the agent in another codebox instance (an exposed one) to do something in its
  workspace, and print its reply. Continue the conversation with `--session ID`.
- `codebox-put FILE [NAME]`: publish a file for the other instances (stored as `<your alias>/NAME`, versioned).
- `codebox-ls [PREFIX]`: list published files.
- `codebox-get ALIAS/NAME[@VERSION] [DEST]`: fetch a published file (its checksum is verified).

Use the exchange (`codebox-put` / `codebox-get`) to pass files between instances, not `codebox-send` replies.

---
