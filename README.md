# Non-Stop Farming for Farming Simulator 25

By Surfin Cowboy Modding.

## [⬇ Download here (FS25_SCG_NonStopFarming.zip)](https://github.com/SurfinCowboy/FS25_NonStopFarming/releases/latest/download/FS25_SCG_NonStopFarming.zip)

**Use only that link.** The green "Code" button and the "Source code" files on the release page do not work as a mod.

The link starts working with the first public release. Until then the mod is in testing.

## What it does

Keeps your machines working where the game would make you stop. It works on base game and mod machines alike.

- **Round balers** without a pre-chamber get one, so the pickup keeps running while the finished bale comes out.
- **Cotton harvesters** without a buffer (Case Module Express) get one too.
- **Baler-wrapper combos** get a key to turn wrapping on and off.
- **Part-formed bales**: any baler can unload a bale before it is full, if you turn that on.
- **Mowers** get a key to limit them to fields, so the meadow grass around the edge is left standing. Each mower remembers it.
- **Direct seeding**: one setting lets every seeder sow straight into stubble.
- **Harvest in rain**: one setting lets combines harvest in rain without losing half the yield.
- **Straw drop delay**: combines can start dropping straw sooner. It never makes a combine slower than its own time.
- **Bananas stay ripe** (Beans and Alpacas DLC): with seasonal growth off, ripe bananas wait to be picked instead of withering.

The pre-chamber has its own bar on the HUD. Nothing changes on the look of the machine.

## Keys

You can change them in the game's controls menu.

- **Left Shift + Z**: turn bale wrapping on or off
- **O**: unload the part-formed bale
- **Left Alt + M**: limit the mower to fields, or allow mowing outside fields. It shows while the mower is unfolded.

## How to install

1. Back up your savegame.
2. Download `FS25_SCG_NonStopFarming.zip` with the link at the top.
3. Put the zip in your mods folder. Do not unzip it. The folder is normally `Documents\My Games\FarmingSimulator2025\mods`.
4. If you have the older `FS25_NonStopFarming.zip` or `FS25_NonStopRoundBaler.zip`, delete it. Old and new must not be switched on together.
5. Start the game and tick Non-Stop Farming in the mod list **before** you load your savegame.

**To update:** replace the old zip with the new one, with the game closed.

**Coming from a test version called `FS25_NonStopFarming.zip`:** the file has a new name, so the game sees it as a new mod and doesn't tick it by itself. Tick it before you load your save. Your settings are kept.

## Settings

Press ESC, then Settings, General, and look for the section "Non-Stop Farming". If you use the ModSettingsHub mod, look under its ModHub tab instead. The settings are saved with each savegame.

| Setting | At first | What it does |
|---|---|---|
| Include baler-wrapper combos | Off | Gives wrapper combos a pre-chamber too |
| Feed chamber directly when clear | On | Once the pre-chamber is empty, crop goes straight to the bale chamber |
| Unload part-formed bales | Off | Lets any baler unload a bale before it is full |
| Direct seeding on all seeders | Off | Every seeder sows like a direct seeder |
| Bananas stay ripe (seasons off) | On | Ripe bananas wait to be picked |
| Harvest in rain | Off | No yield loss in rain |
| Straw drop delay | Game's own | Game's own, or 0.5 to 4.5 seconds |
| Debug | Off | Writes more to `log.txt`, for finding problems |

## Multiplayer

- Every player and the server need **the exact same zip**. Download it from the same release.
- Only the host or an admin can change the settings. Everyone gets them when they join.
- It has run on a dedicated server, with up to four players on at once. The settings, the mower key and non-stop round baling have been used on that server.

## Good to know

- **Do not use it with FS25_UnloadBalesEarly.** This mod does the same job, and the two together can stall the baler.
- Baler-wrapper combos still pause the pickup while a finished bale waits for the wrapper to finish the one before it. That is how it is meant to work. It shows most with silage, and with a baler that has been made faster or wider. Slow down a little, or turn wrapping off.
- Direct seeding missed a few patches in our first test. We are still checking whether that is the mod or the game.
- Limiting a mower to fields has not been checked with a helper driving.
- A Göweil stationary baler once wrapped its first two bales with wrapping switched off. We have not seen it since.
- The German texts have not been checked by a German speaker yet.
- Limiting a mower to fields doesn't protect planted grass that grows off a field. The game counts that as field grass.
- Removing the mod from a savegame can leave a warning in the log about a tank that no longer exists. Empty the balers first to avoid it.

## Found a problem?

Open the [Issues page](https://github.com/SurfinCowboy/FS25_NonStopFarming/issues), click "New issue", and write:

1. What you did, and with which machine.
2. What happened, and what you expected.
3. The mod version, and whether you were in single player or multiplayer.

Please add your `log.txt` from `Documents\My Games\FarmingSimulator2025`. Copy it **before you start the game again**, because the game replaces it every time it starts. The log can show your Windows user name and your list of mods, so look through it first if that matters to you.

## Licence

All rights reserved. You may play the mod, put the unchanged zip on your server and show it in videos and streams. Please don't upload it anywhere else, change and re-release it, or sell it: share a link to this page instead. The details are in [LICENSE](LICENSE).

Non-Stop Farming is a fan-made mod. It is not made or supported by GIANTS Software.

What changed in each version: [CHANGELOG.md](CHANGELOG.md)
