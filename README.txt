NFC CASINO 4.0 — многстраничная структура.

Файлы:
- index.html — вход/регистрация и главная
- slots.html — слоты (подключены к RPC play_slots)
- roulette.html — отдельная страница (пока дизайн-заглушка)
- blackjack.html — отдельная страница (пока дизайн-заглушка)
- leaderboard.html — общий и отдельные рейтинги
- profile.html — профиль и ежедневный бонус
- admin.html — админ-панель
- css/style.css — общий дизайн
- js/config.js — настройки Supabase
- js/supabase.js, js/common.js — подключение и общие функции

Перед запуском:
1. Открой js/config.js и вставь Project URL и Publishable key.
2. SQL в Supabase должен содержать базовый supabase.sql, admin migration (назначение is_admin для твоего ника), и slots-server.sql.
3. Загрузи всю структуру с сохранением папок в корень GitHub Pages.
4. Не публикуй secret/service_role key.

Важно: слоты используют серверную функцию play_slots. Рулетка и блэкджек пока имеют отдельные страницы оформления, но серверная игровая логика ещё не реализована — не показывай их как доступные игры до следующего этапа. Данные и баланс виртуальные.

Рулетка: выполни roulette-server.sql в Supabase SQL Editor. Это добавит серверную функцию play_roulette. Без этого SQL игра не сможет делать ставки.

Блэкджек: выполни blackjack-server.sql в Supabase SQL Editor. Это создаст закрытую таблицу игровых сессий и RPC blackjack_action. Затем замени blackjack.html из этого архива. Сервер хранит колоду и карты, браузер не определяет результат.
