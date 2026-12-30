# Fleet privacy policy

Last updated: 30 December 2026

Fleet has no account, no analytics and no ads. The developer receives none of your data.

**Your servers.** Fleet talks directly to the servers you enroll, over your own network. It sends them your device's name, its public key and, if your watcher supports push, a notification token.

**On your device.** The private key stays in the Secure Enclave. The list of servers and your settings are kept on the device.

**SSH and Screen Sharing.** The username and password you type are kept on the device, the password behind Face ID, and are sent only to that server.

**Camera and Face ID.** The camera is used only to scan enrollment codes. Face ID is handled by iOS, and Fleet only learns whether it succeeded.

**Notifications.** If your watcher is set up for push, it sends notifications through Apple.

Questions: https://github.com/gustaferiksson/fleet/issues
