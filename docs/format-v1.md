# Format version 1

How `SealedSealCore` derives keys and stores encrypted data. The format is frozen by the test vectors in `Packages/SealedSealCore/Tests/SealedSealCoreTests/Vectors/format-v1.json`: nothing described here changes without a new version number.

## Conventions

- `‖` joins bytes; numbers in parentheses are lengths in bytes.
- All format strings are ASCII, without a terminating zero.
- All encryption is AES-256-GCM with a 256-bit key, a random 12-byte nonce new for every encryption, and a 16-byte tag.
- "Authenticated data" is the additional authenticated data (AAD) of GCM. It is not stored; the reader builds it again.
- In JSON, binary values are Base64 strings (standard alphabet with padding).

## Key chain

| Key | Where it comes from | What it is for |
| --- | --- | --- |
| Vault key | 32 random bytes | Only for deriving the keys below; it never encrypts data directly |
| Password key | Argon2id from the password | Wraps the vault key |
| Recovery key | 32 random bytes | Wraps the vault key |
| Catalog key | HKDF, `info` = `sealedseal/v1/catalog` | Catalog entries |
| Thumbnail key | HKDF, `info` = `sealedseal/v1/thumbnail` | Thumbnails |
| File key | HKDF, `info` = `sealedseal/v1/file/` ‖ file ID (16) | Chunks of one file |

HKDF is HKDF-SHA256 (RFC 5869) with the vault key as the input key material, an empty salt and a 32-byte output. The file ID is 16 random bytes and is not secret.

## Password

1. The password is normalized to Unicode NFC and encoded as UTF-8, so that the same password typed on a Mac and on an iPhone gives the same key.
2. Argon2id version 1.3 with parallelism 1, a 16-byte salt and a 32-byte output derives the password key.

The parameters are stored in the vault header:

| Parameter | Default for a new password | Accepted when reading |
| --- | --- | --- |
| `salt` | 16 random bytes, new for every wrapping | exactly 16 bytes |
| `opsLimit` (passes) | 3 | 1 to 20 |
| `memLimitBytes` | 67108864 (64 MiB) | 8192 (8 KiB) to 1073741824 (1 GiB) |

A header with parameters outside these bounds is treated as damaged. Values above the upper bounds therefore need a new header version.

## Vault header

A JSON object with these fields; it contains nothing readable:

| Field | Value |
| --- | --- |
| `version` | the number 1 |
| `vaultID` | UUID as an uppercase string with hyphens |
| `kdf` | object with `salt` (Base64), `opsLimit` and `memLimitBytes` |
| `wrappedByPassword` | wrapped vault key (Base64) |
| `wrappedByRecovery` | wrapped vault key (Base64) |

A wrapped vault key has 60 bytes: nonce (12) ‖ ciphertext (32) ‖ tag (16). It has no version byte of its own; the `version` field of the header applies.

| Wrapped with | Authenticated data |
| --- | --- |
| Password key | `sealedseal/v1/wrap/password` ‖ vault ID (16) |
| Recovery key | `sealedseal/v1/wrap/recovery` ‖ vault ID (16) |

The vault ID in the authenticated data is the 16 bytes of the UUID in the order in which it is written.

## File chunks

A file is split into chunks of 4194304 bytes (4 MiB) by default. The chunk size and the length of the file are stored in the catalog entry. All chunks are full except the last one, which may be shorter. A file whose length is an exact multiple of the chunk size has no extra empty chunk; an empty file has exactly one empty chunk.

Sealed chunk, 29 bytes longer than its content: version (1), always 1 ‖ nonce (12) ‖ ciphertext ‖ tag (16).

Key: the file key. Authenticated data (29 bytes): `SSF1` (4) ‖ file ID (16) ‖ chunk index from 0 as an unsigned 64-bit big-endian number (8) ‖ 1 for the last chunk, otherwise 0 (1).

A chunk therefore cannot be moved to another position or file, and a file cannot be cut off at a chunk boundary without notice.

## Catalog entries

Sealed entry, 29 bytes longer than its content: version (1), always 1 ‖ nonce (12) ‖ ciphertext ‖ tag (16).

Key: the catalog key. Authenticated data: `sealedseal/v1/catalog/` ‖ record name in UTF-8. The record name is the random identifier of the record that holds the entry, so an entry cannot be moved under another record.

The content is a UTF-8 JSON object with keys sorted by name. Fields without a value are left out. A reader ignores fields it does not know.

| Field | Value |
| --- | --- |
| `id` | file ID: object with `bytes` (Base64 of 16 bytes) |
| `parentID` | ID of the parent folder, same shape as `id`; missing at the top level |
| `name` | name of the file or folder |
| `kind` | `folder`, `photo`, `video`, `pdf`, `text` or `other`, which is any other file |
| `layout` | object with `chunkSize` and `plaintextLength` in bytes; always missing for a folder |
| `createdAt`, `modifiedAt` | seconds since 1970-01-01 00:00 UTC, may have a fractional part |
| `originalDate` | when the photo was taken or the document made, same form; always missing for a folder, and in entries stored before the field existed |
| `trashedAt` | when the entry was moved to the trash, same form; missing when it is not there |
| `deletedAt` | when the item was permanently deleted, same form; missing for an existing item, and in entries stored before the field existed |

`other` was added to version 1 later. A reader that does not know the value of `kind` must refuse the whole entry and keep it sealed. Older versions of the app do so: they count the entry as unreadable, as the entry of a newer version, and never send anything over it.

### Tombstones

The entry of a permanently deleted item stays as a tombstone, so that the item does not come back from another device. It is an ordinary sealed entry under the same record name:

- `name` is empty, `originalDate` and `trashedAt` are missing,
- `deletedAt` and `modifiedAt` are the time of the deletion,
- `id`, `parentID`, `kind`, `layout` and `createdAt` stay.

## Thumbnails

Sealed thumbnail, 29 bytes longer than its content: version (1), always 1 ‖ nonce (12) ‖ ciphertext ‖ tag (16).

Key: the thumbnail key. Authenticated data (40 bytes): `sealedseal/v1/thumbnail/` (24) ‖ file ID (16). The content is the bytes of the image; this format does not say which image format they are in.

A thumbnail therefore cannot be shown for another file.

## What the version number means

The first byte of a chunk, of a catalog entry and of a thumbnail and the `version` field of the header say how to read the rest. This document describes version 1 of all four. A reader that finds another number refuses the data as an unsupported version and does not try to read it. Any change of a layout, a format string, an algorithm or the meaning of a field needs a new number, and version 1 must stay readable.

## Test vectors

The file contains these outputs. Byte strings are in lowercase hex, except in `header`, which has the form described above.

| Field | Inputs besides the common ones |
| --- | --- |
| `catalogKey`, `thumbnailKey`, `fileKey` | – |
| `passwordKey` | – |
| `sealedChunk` | content `sealedseal`, index 0, last chunk |
| `sealedThumbnail` | content `sealedseal`; the file ID below |
| `sealedEntry` | the entry below, record name `rec-1`; sealed before `originalDate` and `deletedAt` existed |
| `sealedEntryWithAllFields` | the same entry with `originalDate` 1600000000.25 and `deletedAt` 1700000300.5, record name `rec-1` |
| `sealedTombstone` | the tombstone of the same entry, deleted at 1700000300.5, record name `rec-1` |
| `recoveryKey` | random, made only for the vectors |
| `header` | wraps the vault key with `passwordKey` and `recoveryKey` |

Common inputs:

- vault key: 32 bytes `07`,
- file ID: 16 bytes `01`,
- vault ID: `00000000-0000-0000-0000-000000000001`,
- password: `příliš` in NFC,
- Argon2id: salt of 16 bytes `02`, `opsLimit` 1, `memLimitBytes` 8388608 (8 MiB; weaker than the default, to keep the tests quick).

The catalog entry: the file ID above, parent ID of 16 bytes `02`, name `Nájemní smlouva.pdf` in NFC, kind `pdf`, chunk size 4194304, length 10000000, created at 1700000000, modified at 1700000100.5, moved to the trash at 1700000200.
