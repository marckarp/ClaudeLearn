<p align="center"><img src="assets/icon.png" width="128" alt="ClaudeLearn icon"></p>

<h1 align="center">ClaudeLearn</h1>

<p align="center"><b>Learn anything with short, animated videos you can interrupt.</b></p>

<p align="center"><a href="https://github.com/marckarp/ClaudeLearn/releases/latest/download/ClaudeLearn.dmg"><img src="assets/download.svg" width="300" alt="Download ClaudeLearn for Mac"></a></p>

<p align="center">Free · Apple chip (M1 or newer) · macOS 15 or later · <a href="#get-started">How to install</a></p>

ClaudeLearn is a Mac app. Type a question and Claude makes a narrated, animated video that explains it. When something
doesn't make sense, pause and ask. You get a new video about just that part, then go back to where you were.

![ClaudeLearn playing a video about why the sky is blue, with your videos on the left and the script on the right](assets/app.png)

## Get started

1. **[Download ClaudeLearn.dmg](https://github.com/marckarp/ClaudeLearn/releases/latest/download/ClaudeLearn.dmg)**.
2. Open the DMG and drag **ClaudeLearn** into **Applications**.
3. Open it. Your Mac blocks it the first time, because the app isn't registered with Apple.
4. Go to **System Settings → Privacy & Security**, click **Open Anyway**, then open it again.

Try the built-in demo without a key. To make your own videos, paste an [Anthropic API key](https://platform.claude.com/settings/keys) on the home
screen. Press **⌘,** and click **Test key and model** to check it.

To use the terminal beside the video, install [Claude Code](https://code.claude.com/docs) and sign in. It uses your own
Claude Code account; making videos uses the API key.

## What you can do

- **Ask about anything**, from "How do vaccines work?" to "How does a GPU run an LLM?"
- **Pause and ask a follow-up**. You can ask about a follow-up too, as deep as you like.
- **Find your way back.** Follow-ups are nested under the video they came from.
- **Learn from your Claude Code work.** Claude Code runs beside the video. Tell it "explain that with a video" and it
  makes one from what you're working on.

## How it works

**1. Ask a question.** Claude plans the video, then writes the script and drawings for several scenes at once. It starts
playing as soon as the first scene is ready.

![The home screen, with a box to type a question](assets/ask.png)

**2. Pause when you're lost.** Press Space or click **I'm confused**, then ask. Claude is told where you paused, so it
knows what "that" means.

![A paused video, with a box asking what didn't make sense](assets/pause.png)

**3. Watch the answer, then go back.** You get a short video about just that part. **Back** returns you to the sentence
where you paused.

![A follow-up video about why the sky isn't violet](assets/follow-up.png)

The drawings are made live, in step with the voice. They aren't AI-generated footage, so text and diagrams stay sharp.

## Use it with Claude Code

Claude Code runs in a terminal beside the video. Pick your project, work as usual, and ask for a video whenever something
is hard to follow:

> Explain how cache.py picks what to drop, with a quick video

Claude Code reads what it needs, chooses what matters and sends it to ClaudeLearn, which makes the video and plays it next
to your conversation. You can pause it and ask follow-ups like any other video.

![Claude Code explaining a file on the right, with a video about it on the left](assets/claude-code.png)

## Models

Videos are made with **Claude Opus 5.6** when you use an Anthropic key. You can pick another Claude model on the home screen
or in Settings.

**Using another server?** If your company or another service gives you access to Claude, enter its address along with your
key. It needs to support Anthropic's Messages API (`/v1/messages`) and accept the key as a bearer token. The app then picks
the newest Claude Opus on offer, or the model you choose.

## Looking things up

When a question needs current or exact facts, Claude checks them before making the video. The sources are listed in the
script beside it. With an Anthropic key, Claude searches the web, which Anthropic charges a little extra for. With another
server, it searches Wikipedia and opens public web pages.

Turn off **Look things up** on the home screen for a faster start. Videos about your Claude Code work never trigger a
search, because Claude Code has already gathered the facts.

## Voices

Kokoro is the default. It's free, runs on your Mac and speaks English. It downloads once (about 550 MB). You can switch
to a built-in Mac voice in Settings. Other languages use the Mac voice.

## Privacy

- Your key is stored in your Mac's Keychain.
- Videos are saved on your Mac, in `~/Library/Application Support/Learn`.
- Your questions go to Anthropic, or to the server you entered. Speech is made on your Mac.
- When Claude looks something up, search words based on your question go to a search service, Wikipedia or the sites it opens.

## Shortcuts

| Key | What it does |
|---|---|
| Space / Esc | Pause / resume |
| ← → | Back or ahead one sentence |
| ⌘[ | Back to the video you came from |
| ⌘1 ⌘2 ⌘3 | Show the video, both, or only Claude |
| ⇧⌘N / ⌘N | New video / new window |

## Build it yourself

You need Apple's Command Line Tools with Swift 6.2 or later (`xcode-select --install`).

```sh
git clone https://github.com/marckarp/ClaudeLearn.git
cd ClaudeLearn
./scripts/build.sh
```

Then double-click **ClaudeLearn** in the `dist` folder.

Other commands:

- Make a DMG to share: `./scripts/make-dmg.sh`
- Retake these pictures: `swift run selfcheck screenshots assets`
- Run the checks: `swift run selfcheck logic`, `swift run selfcheck online` and `swift run selfcheck visual <folder>`

## Feedback

This is an early version. Tell me what you asked, whether the video helped and where you got stuck by
[opening an issue](https://github.com/marckarp/ClaudeLearn/issues/new).

## Credits

The voice runs on [FluidAudio](https://github.com/FluidInference/FluidAudio) with
[Kokoro](https://huggingface.co/hexgrad/Kokoro-82M), and the terminal is
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm). Their licenses are in
[ThirdPartyLicenses.txt](ThirdPartyLicenses.txt), which is also inside the app.

---

ClaudeLearn is an unofficial project. It is not made, endorsed or sponsored by Anthropic. Claude is a trademark of
Anthropic.
