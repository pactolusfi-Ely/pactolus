// What the site uses from WalletConnect: the provider and a QR code generator. Loaded only when WalletConnect is chosen.
import { EthereumProvider } from "@walletconnect/ethereum-provider";
import qrcode from "qrcode-generator";
window.WCKit = { EthereumProvider, qrcode };
