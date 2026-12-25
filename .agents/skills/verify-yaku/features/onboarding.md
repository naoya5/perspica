# First-run guide

Polly comes up from the Dock, greets, leaps behind the card and holds it (SPEC 4.7). The card has four pages: ようこそ, モデル, アクセシビリティ, メニューバー. At the end Polly flies into the menu bar icon and the manager opens.

## Sub-features

- `onboarding-entrance` plays the light, the greeting and the leap (about 5 s). A click, Return, Space or Esc skips it.
- `onboarding-pages` walks through the four pages. The licence is a page of the card, not a sheet.
- `onboarding-permission` keeps Polly's eyes covered until the permission is granted.
- `onboarding-home` ends in the icon, or in the notch when the icon is hidden behind it.
- `onboarding-calm` is the guide without movement, for Reduce Motion.

## How to get to it (user POV)

- Launch the app for the first time, or again after the guide was closed with × or ⌘W.

## Driving it with yaku-verify

- **One page.** Run `$V shot onboarding-<n> WAIT=6 --demo-surface onboarding --demo-page <n> --demo-quit-after 30`, where `<n>` is 1 to 4. The card is there at once, without the entrance.
- **The whole guide.** Run `$V run onboarding-full WAIT=23 --demo-surface onboarding --demo-screen 1 --demo-backdrop dark --demo-next-at 8.5,11,17,19.5 --demo-grant-at 14.5 --demo-quit-after 23`, and record the screen meanwhile with `screencapture -v -C -x -D <display> -V 23 <new file>`, because a still cannot show the leap. The log must have `landed on the card`, `page=2`, `page=3`, `page=4`, `finished` and `windows gone`, in that order. In the film Polly comes out laughing with her eyes shut and opens them about half a second later. Do it once with `--appearance light --demo-backdrop light`.
- **Skipping.** Put the first `--demo-next-at` time at 1.7. The log says `entrance skipped`, and the first page is there about a second later.
- **Real clicks.** Run `$V run onboarding-clicks WAIT=15 --demo-surface onboarding --demo-screen 1 --demo-page 1 --demo-grant-at 99 --demo-click "250,528;250,747;108,781;390,797;390,656;250,679" --demo-click-at 3,4.5,6,7.5,9,11 --demo-quit-after 15`. It clicks はじめる, 取得する, やめる on the licence, あとで, あとで and 使い始める. The points are for the card's window on a display with a notch; on the others the last page is one line shorter or longer.
- **The download.** Only on a Mac where the owner has already accepted the licence. Copy the installed 0.8B model to `<data folder>/models/<file name>.partial` (`cp -c` takes no room) and cut its last 4 MB off with `truncate -s 569000000`. Then start the packaged app on `--demo-page 2` with `--demo-click "250,747;250,732" --demo-click-at 2.6,4`. It agrees, resumes the file, checks its SHA-256 and has it after about 5 s: the row fills up in yellow, then says 取得済み, and Polly cheers. Without the partial file, a third click on `392,527` a few seconds later cancels, and the log says `download cancelled at … bytes`.
- **Which model is used.** The app must use the model that is ticked. Prepare `<data folder>/models` and `<data folder>/settings.json` before the start. A file of exactly the right size counts as installed, so `truncate -s 1807199392 plamo-3-translate-2b-Q4_K_M.gguf` stands in for 2B and takes no room, and `{"selectedModelID": "2b"}` makes it the one in use. The rows of the models are at `250,527`, `250,589` and `250,652`, and the yellow button at `250,747`. Read `selectedModelID` in `settings.json` and the log line `engine: restarting for a model change` afterwards:
  - Tick an installed model and go on: it switches at once.
  - Fetch a model as under **The download**, but cut off 64 MB, and finish the guide meanwhile: it switches after `download verified`.
  - The same with a small download while `--demo-pdf` translates a paper: it switches after `PDF work finished`.
  - Tick the model in use again while the other one is fetched, and go on: it does not switch.
- **Calm.** Add `--demo-reduce-motion`, and `--demo-reduce-transparency` for the solid card.
- **CPU.** Run `$V cpu onboarding 8 10 --demo-surface onboarding --demo-page 3 --demo-quit-after 60`. The goal with the guide open and settled is under 1 % (SPEC 14). It was 0.20 to 0.40 %. Nobody may touch the Mac meanwhile: Polly's eyes follow the pointer, and a run with someone at the mouse gave 2.2 %.

## Gotchas

- The guide opens on the display with the pointer. Add `--demo-screen 0` for the display with the menu bar, or 1 for the next one, so that runs can be compared.
- The end depends on the display: a log line says `home=icon(…)` or `home=notch`. Check both when the Mac has a notch and an external display.
- `--demo-click` does not find the card when `--demo-backdrop` is set.
- 同意して取得する starts a real download of 0.57 GB. Do not click it without the preparation under **The download**.
- The bare binary has no licence text beside it, so the licence page says that the text is missing and its button stays off. To see the text, run the packaged app: build it with `app/make-app.sh` and set `YAKU_VERIFY_BINARY` to `app/build/Perspica.app/Contents/MacOS/Yaku`.
- With a backdrop, the manager opens behind it at the end. Read the log line `manager: appeared` instead. The packaged app can log it at the start too: macOS brings back the window that the installed app had open.
- A window capture has only the card and Polly. The entrance and the flight are in two other windows, so record the screen.
- `screencapture -v` does not overwrite a file. Without a new name the old film stays and looks like the new one.
