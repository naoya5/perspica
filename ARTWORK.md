# Artwork

[日本語](#日本語) · [English](#english)

## English

The [MIT license](LICENSE) covers Perspica's source code and documentation.
It does not cover the artwork below. That artwork is Copyright (c) 2026 naoya5,
all rights reserved.

| Artwork | Files |
| --- | --- |
| Polly, the mascot (every pose, crop and part) | `app/Resources/Polly.xcassets/`, `marketing/movie/polly/`, `site/assets/polly/` |
| The app icon, the favicon and the icon candidates | `app/Resources/Perspica.icon/`, `site/assets/icon.png`, `site/assets/favicon.png`, `design/app-icon/*.icon/` |
| The movie and its poster | `site/assets/perspica.mp4`, `site/assets/poster.jpg` |

You may:

- use these files, unchanged, to build and run Perspica from this repository;
- show them, unchanged, when you write about or link to Perspica.

Anything else needs the author's permission. In particular, an app you distribute
that is built from a fork must use its own icon and must not use Polly.

The code that draws or animates Polly (for example
`app/Sources/Yaku/Design/Mascot/PollyImage.swift` and
`app/Sources/Yaku/Surfaces/Onboarding/Stage/`), the scripts that make the
icon candidates and the movie, and the screenshots in `site/assets/shots/` stay
under the MIT license.

Versions of the repository published on 2026-11-15 before this file was added
included this artwork without this notice. This file applies from then on.

### Where the artwork comes from

Polly was drawn for Perspica on 2026-11-13 with OpenAI image generation, through
the author's own account. It is a one-of-a-kind character, not a shared library
mascot. The parts she is animated from in the first-run guide
(`Polly.xcassets/Polly/Rig/`) were made on 2026-12-25 in the same way, from the
same character. The icon candidates are SVG artwork made with the fonts listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md#icon-artwork). The author made the
movie, picture and sound, without third-party music or footage.

## 日本語

[MITライセンス](LICENSE)の対象は、Perspicaのソースコードと文書です。
下の表の作品は対象外で、著作権はnaoya5が保有します（Copyright (c) 2026 naoya5, all rights reserved）。

| 作品 | ファイル |
| --- | --- |
| マスコットのPolly（すべてのポーズ・切り抜き・部品） | `app/Resources/Polly.xcassets/`、`marketing/movie/polly/`、`site/assets/polly/` |
| アプリアイコン、ファビコン、アイコン案 | `app/Resources/Perspica.icon/`、`site/assets/icon.png`、`site/assets/favicon.png`、`design/app-icon/*.icon/` |
| 紹介動画とそのポスター画像 | `site/assets/perspica.mp4`、`site/assets/poster.jpg` |

次のことは自由にできます。

- このリポジトリからPerspicaをビルドして使うときに、これらのファイルを変更せずに使う
- Perspicaを紹介・リンクするときに、これらを変更せずに表示する

それ以外の利用には作者の許可が必要です。特に、フォークからビルドしたアプリを配布するときは、
独自のアイコンを使い、Pollyを使わないでください。

Pollyを描画・アニメーションさせるコード（`app/Sources/Yaku/Design/Mascot/PollyImage.swift`、`app/Sources/Yaku/Surfaces/Onboarding/Stage/`など）、
アイコン案と動画を作るスクリプト、`site/assets/shots/`のスクリーンショットはMITライセンスのままです。

2026-11-15にこのファイルを加える前に公開した版には、この案内なしでこれらの作品が含まれていました。
この案内は、このファイルを加えた時点から適用します。

### 作品の出所

Pollyは2026-11-13に、作者自身のアカウントでOpenAIの画像生成を使い、Perspicaのために描いたものです。
他の人と共有するライブラリのマスコットではなく、一点ものです。初回の案内で動かす部品
（`Polly.xcassets/Polly/Rig/`）は、2026-12-25に同じ方法で、同じキャラクターから作りました。アイコン案は、
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md#icon-artwork)に記載したフォントで作ったSVGの作品です。
紹介動画は、映像も音も作者が作ったもので、第三者の音楽や映像は使っていません。
