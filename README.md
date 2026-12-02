# R8Film

An iOS app that downloads RAW photos from a Canon EOS R8 over Wi-Fi and develops them with physically simulated film stocks (spektrafilm, ported from darktable to Metal).

## Disclaimer

This app was heavily vibecoded, but claude seems to have to a proper job. I don't have the time nor knowledge to be able to code it myself.

## Camera access (CCAPI)

The app talks to the camera through Canon's Camera Control API: register in Canon's developer programme ([Canon SDK sign-up](https://www.canon-europe.com/business/imaging-solutions/sdk/)), then activate CCAPI on the camera with the tool Canon provides. The Film Lab works without a camera, on any RAW or JPEG from Photos or Files.

## Building

Open `R8Film-xcode.xcodeproj` in Xcode 27 or later, choose your team under Signing & Capabilities, and run on an iPhone; or run `scripts/export-ipa.sh -h` to export an `.ipa`.

## Licence

GPL v3 or later (`LICENSE`). Film profiles are spektrafilm by Andrea Volpato, CC BY-SA 4.0; see `NOTICE.md` for all credits. Not affiliated with Canon.
