# WalletConnect bundle

Builds `site/js/vendor/walletconnect.js` (loaded only when someone picks WalletConnect).

    npm ci --ignore-scripts
    npm audit && npm audit signatures
    node build.mjs            # writes the file and prints its hash
    node build.mjs --check    # only compares

Built on 2026-12-22 with Node 25.9.0 and npm 11.12.1.

| | version | integrity (package-lock.json) |
|---|---|---|
| @walletconnect/ethereum-provider | 2.26.2 | `sha512-q7EjNHo82TTuQLaoOPEj24LKEee8KwLcCnOt0mrr/fFNI/MegG4mZklXVU7V+InkTR/DBkN0jvXU1DCmQ3kyKw==` |
| @walletconnect/universal-provider | 2.26.2 | `sha512-/LRoxBaFogC3+EeKZeqDZ8YPb4OSHbcfOYOHspd8m74GAwvOXUNmwRmEfInXtdXD7HdzSiZVPOVsiAjXZLEBkg==` |
| @walletconnect/sign-client | 2.26.2 | `sha512-w5Reu2ZdrEQQfQetpVLaUBB05IWbGTfZiSNf8DM6QxVbzIxEci8WDiNNZcUeU/go6pm8fQOcry3cQKWNzWPgaQ==` |
| @walletconnect/core | 2.26.2 | `sha512-sGDUTVozf2C4cO+a2jUPu/mA1vUVcmy88PxF4rAQ/BOQWn54cPX9h60tRKeVuhCd70E0mRpOb7uaczA6ITnbTg==` |
| qrcode-generator | 2.0.4 | `sha512-mZSiP6RnbHl4xL2Ap5HfkjLnmxfKcPWpWe/c+5XxCuetEenqmNFf1FH/ftXPCtFG5/TDobjsjz6sSNL0Sr8Z9g==` |
| esbuild (build only) | 0.28.2 | `sha512-HKVLS8dvII+xoKW9kmqxbRKrnWEXfJJr/FZhhJmiqIB0e053QNYFqOBouTMO/k5sID4MvCiUCvv8b9M4h32wIA==` |

- `package-lock.json` sha256 `3b004b052b2a76abb2b1e3a1a9a8cb40547d5c831b8ce9287e4cb896e646ed2a`
- `site/js/vendor/walletconnect.js` 508092 bytes, sha256 `de8ba490fd6c61941ec2b546ef99d92093a2fd35e194e90a205f1e3b47bcac18`
- npm audit on that day: 0 advisories. All 285 packages have a valid registry signature.
- `overrides` in package.json lift `semver` and `zod` to patched versions. Both only belong to AppKit, WalletConnect's own
  pop-up. The site draws its own dialog, so AppKit is replaced by a stub and neither package is in the bundle.

After an update: raise `?v=` for the file in `site/js/eth.js`, and update the table and hashes above.
