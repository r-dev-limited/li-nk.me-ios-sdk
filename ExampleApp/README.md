# ExampleApp (iOS)

Open `ExampleApp.xcodeproj` in Xcode. The app uses the local LinkMeKit Swift package. In the private Run scheme environment set `LINKME_APP_ID`, the app-scoped client read key `LINKME_APP_KEY` and optionally `LINKME_BASE_URL`. Without an app ID the sample skips configuration. Do not share or commit the scheme values.

Test a Universal Link on cold and warm launch. To try the optional invite flow, explicitly paste a code on the home screen. iOS 16 and later use the system PasteButton. Older versions use a text field. The sample skips automatic deferred claims and tracking prompts.
