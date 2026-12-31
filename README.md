# Augmented Desktop Switcher — macOS

Équivalent macOS de [`augmented-desktop-switcher`](https://github.com/arthurkowskii/augmented-desktop-switcher) (fork Windows) : changer de bureau avec `⌥` + chiffre, déplacer la fenêtre active vers un autre bureau, la redimensionner et la déplacer par pas de 96 px.

Écrit en [Blood](https://blood-lang.org) (0.0.28) avec un pont C/Objective-C mince pour les API Apple. Binaire natif d’environ 250 Ko, sans Electron, sans dépendance à Blood à l’exécution, sans réseau ni télémétrie.

## Raccourcis

Les touches de la rangée du haut sont des **positions physiques** : sur un clavier AZERTY (Apple French), ce sont `& é " ' ( - è _ ç` ; sur un clavier QWERTY, `1 2 3 4 5 6 7 8 9`. Sur AZERTY, `⌥` + `&` et `⌥` + `1` (`⌥⇧&`) changent donc tous deux de bureau ; pour déplacer une fenêtre vers un bureau, utilise `⌥⌃` + la même touche (le déplacement inter-bureaux reste expérimental, voir plus bas).

| Raccourci | Action |
| --- | --- |
| `⌥` ou `⌥⇧` + rangée 1–9 ou pavé numérique 1–9 | Changer de bureau |
| `⌥⌃` + rangée 1–9 ou pavé numérique 1–9 | Déplacer la fenêtre active vers ce bureau et suivre |
| `⌥U` | Largeur −96 px |
| `⌥I` | Hauteur −96 px |
| `⌥O` | Hauteur +96 px |
| `⌥P` | Largeur +96 px |
| `⌥⇧←` / `⌥⇧→` / `⌥⇧↑` / `⌥⇧↓` | Déplacer la fenêtre de 96 px |

Le redimensionnement garde le coin haut-gauche fixe. Les fenêtres en plein écran sont ignorées ; une fenêtre simplement zoomée peut être redimensionnée. Les touches de chiffres fonctionnent aussi sur le pavé numérique.

## Configuration automatique

Au démarrage, l’app fait tout ce que macOS permet à une app de faire seule :

1. **Raccourcis Mission Control** : elle active et enregistre **Passer au bureau 1…9** (`⌃1…⌃9`) et **Bureau à gauche / à droite** (`⌃←/⌃→`), immédiatement et pour les prochaines sessions. Le menu propose aussi « Réactiver ⌃1…9 automatiquement ».
2. **Autorisation de contrôle des apps** : si elle manque ou est partielle, l’app affiche un guide, demande l’autorisation à macOS (ce qui la place dans « Demandées récemment ») et ouvre le bon panneau de réglages. Dès que l’autorisation est complète, elle active ses raccourcis sans redémarrage.

### macOS 27.3 et plus récent : « System & App Protection Override »

Depuis macOS 27.3, l’ancienne case Accessibility est réservée aux technologies d’assistance ; les apps qui contrôlent d’autres apps passent par **Confidentialité et sécurité → Système et protection des apps** (*System & App Protection Override*). L’app a besoin du **contrôle complet** :

1. Cliquer sur **+** puis choisir **Augmented Desktop Switcher** (souvent sous « Demandées récemment »).
2. Choisir **« Override System Protections »** (contrôle de tout le Mac), et non « Choose Apps ».
3. Cocher les 5 avertissements, autoriser, puis saisir son mot de passe.

« Choose Apps » ne suffit pas ici : une autorisation par app limite l’accès aux fenêtres et **ne permet pas d’envoyer les événements clavier** (`CGEventPost`) utilisés pour les raccourcis Mission Control.

macOS interdit à une app de s’accorder elle-même cette autorisation : la validation du système et le mot de passe sont un passage obligé. Le reste est automatique.

Une seule instance de l’app peut tourner à la fois : rouvrir l’app pendant que l’agent de connexion tourne ne crée ni second agent, ni seconde icône, ni nouvelle demande d’autorisation. Le guide vérifie aussi l’autorisation réelle (contrôle des apps + envoi d’événements clavier) avant de s’afficher.

### macOS 15 à 27.2

L’app demande l’accès et ouvre **Confidentialité et sécurité → Accessibilité** ; il suffit d’activer le commutateur de l’app.

Sans `⌃1…9`, la bascule de bureau fonctionne quand même via `⌃←/⌃→` (plus lent). Le déplacement d’une fenêtre vers un autre bureau nécessite `⌃1…9`.

## Installation

Prérequis : macOS 15 ou plus récent sur Apple Silicon, Xcode / Command Line Tools, [Blood 0.0.28](https://github.com/anomalyco/blood/releases/tag/v0.0.28).

```sh
curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version 0.0.28
git clone https://github.com/arthurkowskii/augmented-desktop-switcher-macos.git
cd augmented-desktop-switcher-macos
./scripts/install.sh
```

L’installeur construit l’app, l’installe dans `/Applications/AugmentedDesktopSwitcher.app`, crée un agent de connexion (`~/Library/LaunchAgents/com.arthurkowskii.augmented-desktop-switcher.plist`) et la démarre.

Si l’app est déjà installée et que vous voulez seulement la reconstruire : `./scripts/build_app.sh`.

## Utilisation

Une icône apparaît dans la barre des menus. Son menu affiche l’état du contrôle des apps (complet / partiel / manquant) et des raccourcis Mission Control, permet de revoir le guide d’autorisation, d’ouvrir les panneaux de réglages, de réactiver `⌃1…9`, et de quitter l’agent.

En ligne de commande :

```sh
ADS="/Applications/AugmentedDesktopSwitcher.app/Contents/MacOS/ads"
"$ADS" doctor              # diagnostic complet
"$ADS" configure           # (ré)active ⌃1…9 et ⌃←/⌃→
"$ADS" list                # bureau courant et nombre de bureaux
"$ADS" switch 2            # bascule vers le bureau 2
"$ADS" move-window 2       # déplace la fenêtre active vers le bureau 2
"$ADS" resize -96 0        # largeur - 96 px
"$ADS" move 0 -96          # déplacement de 96 px vers le haut
```

`switch`, `move-window`, `resize` et `move` sont principalement utiles pour tester ou scripter ; les raccourcis globaux sont le mode d’utilisation normal.

## Limites connues

- **macOS 27.3+** : Apple a bloqué les API privées de changement de bureau. L’app passe donc par les raccourcis Mission Control natifs émulés (avec l’animation système) ; le saut est direct si `⌃1…9` sont actifs, sinon elle marche de bureau en bureau avec `⌃←/⌃→`.
- **Déplacement d’une seule fenêtre vers un autre bureau** : plus d’API publique fiable. L’app utilise le contournement Dock `CoreDockSendDragWindowMessage` + raccourci `⌃N`, avec vérification de l’appartenance de la fenêtre au bureau cible et nettoyage garanti de l’état Dock. C’est expérimental et dépendant de macOS ; `doctor` indique si les symboles nécessaires sont présents. Un échec est signalé, jamais compté comme un succès.
- **Un seul écran** : la v1 ne gère pas « Displays have separate Spaces » avec plusieurs écrans ; `doctor` le signale.
- **Applications récalcitrantes** : certaines apps refusent de redimensionner/déplacer leur fenêtre via Accessibility ; l’action est alors ignorée avec un message.
- **Signature ad-hoc** : macOS peut lier l’autorisation au binaire signé. Après une reconstruction, il peut être nécessaire de refaire l’étape d’autorisation (une seule fois par version installée).
- **Blood est en pré-alpha** : la version du compilateur est épinglée à 0.0.28 dans `package.blood`.

## Désinstallation

```sh
./scripts/uninstall.sh
```

Supprime l’agent de connexion, l’app dans `/Applications` et son journal. Les raccourcis Mission Control activés restent actifs ; vous pouvez les désactiver dans Réglages Système → Clavier → Raccourcis clavier → Mission Control.

## Architecture

- `src/*.blood` — cœur Blood : table des raccourcis, géométrie, CLI, diagnostic, boucle de l’agent.
- `bridge/ads_bridge.m` — pont C/Objective-C : event tap `CGEvent`, API Accessibility, lecture des bureaux via SkyLight, contournement Dock, `NSStatusItem`.
- `packaging/Info.plist` — bundle `.app` (`LSUIElement`, sans icône Dock).
- `scripts/` — build, installation, désinstallation.

L’app ne demande ni root, ni désactivation de SIP, ni accès réseau. L’autorisation de contrôle des apps est utilisée pour intercepter les raccourcis `⌥…`, lire/modifier la fenêtre active et poster les événements clavier des raccourcis Mission Control. Les raccourcis Mission Control activés par l’app sont documentés ci-dessus ; ils restent modifiables dans Réglages Système → Clavier → Raccourcis clavier → Mission Control.

## Développement

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood check
blood test
./scripts/build_app.sh
```

Tests unitaires Blood : correspondance touches → actions, pavé numérique, combinaisons ignorées, bornes de taille, déplacement de 96 px. La validation réelle (Accessibilité, bascule de bureaux, déplacement de fenêtre) se fait avec `doctor` et les commandes CLI ci-dessus.

## Crédits

Inspiré du fork Windows d’Arthur Kowskii, lui-même basé sur [`pmb6tz/windows-desktop-switcher`](https://github.com/pmb6tz/windows-desktop-switcher). Le contournement de déplacement de fenêtre s’appuie sur les recherches publiées autour de `CoreDockSendDragWindowMessage` (voir [`mikker/Dinky#96`](https://github.com/mikker/Dinky/issues/96)). Licence MIT.
