# The CloudKit schema

`Config/CloudKitSchema.ckdb` describes the record types of the container `iCloud.com.sealedseal.app` in the [CloudKit Schema Language](https://developer.apple.com/documentation/cloudkit/integrating-a-text-based-schema-into-your-workflow). The owner imports it into the development environment and deploys it to production. No development build is needed and nothing is typed by hand.

**In production no record type and no field can ever be removed**, and a field cannot change its type. New ones can be added later in the same way.

## What must be there

| Record type | Field | Type | Content |
| --- | --- | --- | --- |
| `Zone` | `id` | `BYTES` | The random identifier of a zone |
| `Vault` | `header` | `BYTES` | The header of the vault with the wrapped keys |
| `Entry` | `sealed` | `BYTES` | The sealed entry of the catalog, also of a removed file |
| | `content` | `INT64` | 0 uploading, 1 complete, 2 removed |
| `Thumbnail` | `sealed` | `BYTES` | The sealed thumbnail |
| `Chunk` | `data` | `ASSET` | A sealed chunk of a file |

- There are no indexes, because the app fetches changes of zones and records by name and never queries. `SchemaFileTests` compares the file with the records the app makes, in both directions.
- No field is `ENCRYPTED`. The app encrypts the data itself before CloudKit gets them, and CloudKit encrypts assets anyway. An existing field [cannot be made encrypted later](https://developer.apple.com/documentation/cloudkit/encrypting-user-data).
- The grants are the usual ones. According to Apple they apply only to the public database, which the app does not use. The private database belongs to its user.
- `Users` belongs to CloudKit and is in every container. The file repeats it exactly as [Apple's empty schema](https://github.com/apple/sample-cloudkit-tooling/blob/main/CKTool-JS/travis-ci/schemas/empty.ckdb) does.
- Zones and subscriptions are not part of the schema. The app creates them for each user.

## Steps for the owner

The names marked with * are not in Apple's documentation, see the end.

1. Sign in to [CloudKit Console](https://icloud.developer.apple.com/) with an account that has admin privileges and open **CloudKit Database**.
2. Choose the container `iCloud.com.sealedseal.app` at the top. Check the name: `iCloud.com.sealedseal.cloudkit-test` belongs to the prototype.
3. Choose the **Development** environment.
4. In the **Schema** section open **Record Types**. In an unused container there is only `Users`. If there is anything else, stop: find out where it comes from before you go on, because everything in development would go to production too.
5. Choose **Export Schema*** and keep the file. Its `Users` must be the same as in `Config/CloudKitSchema.ckdb`, apart from spaces. If it differs, stop and report it.
6. Choose **Import Schema*** and the file `Config/CloudKitSchema.ckdb`. If the Console refuses it, nothing has changed in production; report the message and do not repair the schema by hand.
7. Open **Record Types** again and compare them with the table above: five types and `Users`, six fields, the same types. **Indexes** has none for the five types.
8. On the left choose **Deploy Schema Changes**. The review must list exactly the five types with their fields and nothing else, except perhaps `Users`. This is the last moment when anything can be taken back.
9. Click **Deploy**.
10. Switch to the **Production** environment and compare **Record Types** with the table once more.

If development contains something that must not go to production, **Reset Environment** on the left returns it to the state of production. It also deletes all records in development.

Only the schema is copied, never records. A build with sync can be used after step 10.

## Could the open parts need another field?

Checked against the code and the [plan of the sync](superpowers/plans/2026-12-30-sync.md):

| Part | Needs in iCloud |
| --- | --- |
| Confirmations of uploads (#147) | Nothing new. Records are looked up by name and `Entry.content` is read |
| Removed files (tombstones) | Nothing new. The time of the removal is inside the sealed entry, the state is `content` = 2 |
| Vault bound to an account | Nothing new. The account is remembered only on the device and compared with `Zone.id` |
| Deleting the vault from iCloud (phase 7) | Nothing new for the deletion itself, which deletes the zones. Telling other devices that it was intended would need a new record type outside these zones |

Another state of an upload is another value of `content`, and the header and the sealed entry can grow inside. A later field is ignored by older versions of the app. A later record **type** in one of the three zones is not: older versions stop with the message that they need an update.

## What could not be checked

Nobody signed in to the Console and the file was not sent to Apple.

- **Import Schema** and **Export Schema**: Apple documents them only for the command line tool [`cktool`](https://developer.apple.com/icloud/ck-tool/), which imports only into development. That the Console has them in its **Schema** section comes from public repositories of other developers. The exact place, and whether the import shows a preview, are not known.
- Whether the file is accepted. The validation of `cktool` needs a token of the account.
- Whether the import in the Console removes types that the file does not contain, as others report for `cktool`. Step 4 makes this irrelevant.
