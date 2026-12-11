# Plan: faster folder listing in libmtp (upstream contribution)

Status: parked, revisit after MTPdroid's own MTP layer works.

## The problem

`LIBMTP_Get_Files_And_Folders` (`src/libmtp.c`) gets the folder's object handles, then calls
`LIBMTP_Get_Filemetadata` for every file: a GetObjectInfo plus a single-object GetObjectPropList.
That is two USB round trips per file, about 11 ms each on a Galaxy S23.

Measured on a Galaxy S23 (One UI, Android MTP), libmtp 1.1.23 vs. a depth-1 GetObjectPropList:

| Folder | libmtp | GetObjectPropList, depth 1 | Same result |
|---|---|---|---|
| DCIM/Screenshots, 1,501 files | 9.5 s | 0.75 s | yes |
| DCIM/Camera, 11,206 files | 128 s | 5.0 s | yes |

libmtp already has the building block, `ptp_mtp_getobjectproplist_generic(params, handle, formats,
properties, groups, depth, ...)` in `src/ptp.c`. Nothing on the listing path uses it.

## The change

One file, `src/libmtp.c`, about 150 lines of C, no public API change.

1. Add a static fast path that `LIBMTP_Get_Files_And_Folders` tries first. Use it only when all hold:
   - `ptp_operation_issupported(params, PTP_OC_MTP_GetObjPropList)`
   - the device entry has no `DEVICE_FLAG_BROKEN_MTPGETOBJPROPLIST`
   - the device is Android (DeviceInfo `VendorExtensionDesc` contains `android.com`), so cameras,
     Garmin watches and old players keep today's behaviour.
2. Call `ptp_mtp_getobjectproplist_generic(params, handle, 0, prop, 0, 1, ...)` once per property:
   ObjectFileName 0xDC07, ObjectSize 0xDC04, ObjectFormat 0xDC02, StorageID 0xDC01,
   ParentObject 0xDC0B, DateModified 0xDC09. Join the results by object handle.
3. Fill each `LIBMTP_file_t` the way `LIBMTP_Get_Filemetadata` does, reusing its type mapping and
   date parsing.
4. On any error, fall back to the existing per-file loop.

Android quirks to handle (all seen on the S23):
- Do not ask for all properties (0xFFFFFFFF): it failed on Camera after ~40 s with 0xA801.
- List a storage's top level with handle 0. 0xFFFFFFFF makes Android scan the whole phone first.
- Depth-1 results include the folder itself; drop it.
- Handle 0 returns every storage's top level; filter by StorageID.

## Who benefits

Every program that lists folders through libmtp, e.g. GNOME Files via gvfs and KDE's MTP support,
on phones whose entry lacks the broken flag: Samsung Galaxy (`0x04e8:0x6860`) and Pixel in plain
MTP mode (`0x18d1:0x4ee1`). 838 of ~1,537 device entries still carry `DEVICE_FLAGS_ANDROID_BUGS`,
which includes the broken flag; each needs a tester before it can be cleared (follow-up PRs).

## Steps

1. Open a GitHub issue on libmtp/libmtp with the numbers above, to check the maintainer
   (Marcus Meissner) wants it. No existing issue or PR covers this as of 2026-12-11.
2. Fork, branch, write the fast path.
3. Test with libmtp's `examples/` tools on the S23 and one other brand: same listing before and
   after, and timings for a large folder.
4. Open the PR with the before/after table.

## Effort and timing

- 2–4 days: reading libmtp internals, the patch, testing on two phones.
- Review: the maintainer merged outside PRs within days to weeks in late 2026.
- Reaching users: only with the next release. v1.1.23 shipped 2026-02-15, about a year after the
  previous one, so expect months before Homebrew and Linux distributions have it.

## References

- The request format and parsing used for the measurements live on in
  `Sources/mtpdroid/MTP.swift` (`Phone.children(of:storage:)` in `Phone.swift` sends the requests).
- libmtp source: https://github.com/libmtp/libmtp
