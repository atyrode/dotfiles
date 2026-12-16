---
name: ask-images-check
description: Run before any question to the operator (the `ask` tool) that includes images. The check refuses images Tern would drop silently (a side over 4096 px, a form over 6,000,000 bytes) and images that are blank or nearly all empty. Use it every time, whoever produced the images.
---

# Ask images check

```console
$ bash ~/.agents/skills/ask-images-check/check.sh <every image path in the form>
```

Send the question only if it exits 0. It reads image headers and file sizes, changes nothing and takes a moment. Never trust a producing agent's reported dimensions or its claim that a board is fine.

| Output | Meaning and fix |
| --- | --- |
| `ok WxH N KB` | Sendable. `WARN: very long` means the longer side is over 3 times the shorter: group it into a few meaningful crops. |
| `TOO BIG` | A side is over 4096 px and Tern drops the image silently. Split at native resolution (`magick in.jpg -crop 3200x2088 +repage out-%d.jpg`); never downscale to fit. |
| `BLANK?` | Almost no pixel information per byte: a failed capture, or all empty margin. Look at it, then crop to the content or drop it. |
| `BATCH` | The images together exceed 6,000,000 bytes and the form loses some. Save big PNG boards as JPEG, or split across asks. |
| `MISSING`, `UNSUPPORTED`, `UNREADABLE` | Not a readable jpg, png, webp or gif at that path. |

The check cannot see scale or legibility. Look at every image yourself, and read the producing agent's report for words such as "shrunk" or "scaled to N %": a downscaled board passes the check and still breaks the rule that images stay legible at native resolution. The image quality rules are in the personal policy's "Questions to the operator" section.
