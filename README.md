# Complete Blood Work

764 everyday tools for your Mac in one app of about 9 MB. It's free and open source, and you don't need an account.

### [⬇ Download for Mac](https://github.com/misbahsy/complete-blood-work/releases/latest/download/Complete-Blood-Work.dmg)

This is the easiest way to get it. Open the file, drag the app to Applications, and you're done. It needs a Mac with Apple Silicon (M1 or newer) and macOS 15 or later.

![The home page, with a search box and rows of tools](docs/home.png)

Type what you need in the search box, such as `heic to jpg`, `20 miles in km` or `password 24`, or drop a file on the window to see the tools that fit it.

## What's in it

| | |
|---|---|
| **Recording studio** | Record your screen, sound and camera. It zooms in where you click. Trim, add captions, and save as a video or GIF. |
| **Screenshot studio** | Capture an area, window or screen. Add arrows and text, blur or cover private details, and put it on a background. |
| **Image studio** | Shrink, resize and convert many pictures at once, including iPhone photos (HEIC). |
| **PDF studio** | Merge, split, reorder, sign, shrink and lock PDFs. |
| **Copy text from screen** | Drag over anything on your screen and copy the words in it. |
| **AI** | Rewrite, translate and summarize text, ask questions about a PDF, or turn a receipt into a spreadsheet. |
| **Small tools** | Hundreds more for pictures, PDFs, video, sound, text, tables, code, design, calculators, invoices and privacy. |

Your original files are never changed. Every tool saves a new file.

| Screenshot studio | Recording studio |
|---|---|
| ![A screenshot with an arrow and a blurred card number](docs/screenshot.png) | ![A recording with its zooms on a timeline](docs/recording.png) |

## Install

1. [Download the app](https://github.com/misbahsy/complete-blood-work/releases/latest/download/Complete-Blood-Work.dmg).
2. Open it and drag **Complete Blood Work** to **Applications**.
3. Open the app from Applications. macOS asks once if you want to open an app from the internet. Click **Open**.

Apple has checked the app for malware (notarized it). The app doesn't update itself, so come back to the [releases page](https://github.com/misbahsy/complete-blood-work/releases) for new versions.

<details>
<summary>For developers: build it yourself</summary>

1. Install Apple's Command Line Tools, if you don't have them:

   ```sh
   xcode-select --install
   ```

2. Install [Blood](https://github.com/anomalyco/blood), the language the app is written in:

   ```sh
   curl -fsSLO https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh && sh install.sh
   ```

3. Get the code and build it:

   ```sh
   git clone https://github.com/misbahsy/complete-blood-work.git
   cd complete-blood-work
   packaging/build.sh --adhoc
   ```

4. Move `build/Complete Blood Work.app` to your Applications folder and open it.

`--adhoc` is for Macs without an Apple developer certificate. macOS will ask for permissions again each time you rebuild. If you have a certificate, leave `--adhoc` out.

</details>

| Shortcut | What it does |
|---|---|
| Control + Option + Space | Open the app from anywhere (you can change this in Settings) |
| Control + Option + 4 | Take a screenshot |
| Control + Option + 5 | Record the screen |

## AI on your Mac

![Asking a question about a PDF, answered by a model on this Mac](docs/ai.png)

The 29 AI tools are off until you choose who answers. To keep everything on your Mac:

1. Install [Ollama](https://ollama.com), a free app that runs AI models.
2. Download a model in Terminal. This one is a few gigabytes:

   ```sh
   ollama pull qwen3:4b
   ```

3. In the app, open any AI tool, click **AI setup**, and connect **This Mac**.

Very small models often get answers wrong. In our tests a 0.6B model misread a one-page lease, so check anything that matters.

### Using a bigger model online

You can also connect OpenAI, Claude or your own [LiteLLM](https://github.com/BerriAI/litellm) gateway with your own key.

- Before anything is sent, the tool shows where your text goes and roughly what it costs.
- Your key is stored in the Mac's Keychain, and is only sent to the service it belongs to.
- You set a monthly limit, and tools stop before they go over it. The app counts from public prices, so your bill from the service is what counts.

**Compare AI models** asks up to three models the same question and shows their answers, speed and cost.

## Privacy

There are no accounts, ads or tracking. The app goes online for two things only:

- **AI tools, if you connect an online AI.** Your text goes to the service you chose.
- **Model prices.** The AI tools download LiteLLM's public price list from GitHub.

The small tools run in a separate process that is cut off from the internet, except for the AI ones.

macOS asks for these permissions the first time you use a tool that needs one:

| Permission | Needed for |
|---|---|
| Screen Recording | Screenshots, screen recordings and copying text from the screen |
| Microphone | Your voice in a recording |
| Camera | Your picture in a recording |
| Speech Recognition | Captions and turning speech into text. The macOS message may say that speech is sent to Apple, but the app only uses the recognizer on your Mac. |

If you say no, the other tools keep working. You can change your mind in System Settings > Privacy & Security.

## Terminal and AI agents

The small tools also work from Terminal:

```sh
alias cbw="'/Applications/Complete Blood Work.app/Contents/MacOS/complete_blood_work'"

cbw find merge pdf           # look for a tool
cbw show compress-image      # see its settings
cbw merge-pdf a.pdf b.pdf    # run it
```

AI agents can use them too, through MCP. For Claude Code:

```sh
claude mcp add --scope user blood-work -- '/Applications/Complete Blood Work.app/Contents/MacOS/complete_blood_work' mcp
```

For other agents, add the same program with the argument `mcp`, or give them the skill file that `cbw skill` prints. The app's Settings page has buttons that copy both.

## Known limits

- This is version 0.1, written in a language that is itself pre-alpha. Expect rough edges.
- Captions and speech to text only work in the languages your Mac can recognize offline.
- Pictures can't be saved as WebP.
- The studios have no command line or agent version.
- These have had little testing on real material: captions, hiding faces in photos, the color picker, and recording with a microphone or camera.

If something breaks, please [open an issue](https://github.com/misbahsy/complete-blood-work/issues) and say which tool it was and what you saw.

## Working on it

The logic and the interface are written in Blood. The files in `native/` are Objective-C, and only connect to Apple's frameworks.

```sh
blood check    # look for mistakes
blood test     # run the tests
```

## License

[MIT](LICENSE)
