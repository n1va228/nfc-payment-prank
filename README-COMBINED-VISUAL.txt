NFC CASINO — Combined Visual v2

This bundle includes the Blackjack Visual v1 build PLUS the Neon Slots visual update.
The Roulette FIX2 layout and the existing navigation/game files from the Blackjack Visual v1 build are retained.

Changed for this combined package:
- slots.html: Neon Slots visual page
- css/style.css: appended slot-specific presentation styles; existing blackjack/roulette styles retained

Install: upload the contents of this archive to the repository root, preserving folders, and overwrite matching files. No SQL migration is required for these visual changes. Hard-refresh with Ctrl+F5.

Note: static checks only; actual Supabase gameplay must be tested on the deployed site.


OFFLINE DICE: Added dice.html (solo vs dealer) and SQL migration sql/12-solo-dice.sql. Run migration once in Supabase SQL Editor.
