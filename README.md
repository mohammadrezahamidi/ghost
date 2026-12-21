name: Build APK
on:
  workflow_dispatch:
  push:
    branches: [main]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: '17'
      - uses: subosito/flutter-action@v2
        with:
          channel: stable
      - name: Build
        run: |
          flutter create --platforms=android --project-name tv_matrix_v3 --org com.tvmatrixv3 app
          cp main.dart app/lib/main.dart
          cp icon.png app/icon.png || true
          rm -rf app/test
          cd app
          flutter pub add shared_preferences crypto
          if [ -f icon.png ]; then
            flutter pub add dev:flutter_launcher_icons
            printf 'flutter_launcher_icons:\n  android: true\n  ios: false\n  image_path: icon.png\n  adaptive_icon_background: "#000000"\n  adaptive_icon_foreground: icon.png\n' > flutter_launcher_icons.yaml
            dart run flutter_launcher_icons
          fi
          sed -i "s#android:label=\"tv_matrix_v3\"#android:label=\"TV Matrix v3 build ${{ github.run_number }}\"#" android/app/src/main/AndroidManifest.xml
          sed -i 's#<application#<uses-permission android:name="android.permission.INTERNET"/><uses-permission android:name="android.permission.ACCESS_WIFI_STATE"/><uses-permission android:name="android.permission.ACCESS_NETWORK_STATE"/><uses-permission android:name="android.permission.CHANGE_WIFI_MULTICAST_STATE"/><application android:usesCleartextTraffic="true"#' android/app/src/main/AndroidManifest.xml
          flutter build apk --release
          mv build/app/outputs/flutter-apk/app-release.apk build/app/outputs/flutter-apk/TVMatrix-v3-run${{ github.run_number }}.apk
      - uses: actions/upload-artifact@v4
        with:
          name: TV-Matrix-v3-run${{ github.run_number }}
          path: app/build/app/outputs/flutter-apk/TVMatrix-v3-run${{ github.run_number }}.apk
