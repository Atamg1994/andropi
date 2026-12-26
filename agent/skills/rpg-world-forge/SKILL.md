---
name: rpg-world-forge
description: Автономная генерация и сборка 2D фэнтези-графики для RPG (персонажи, слои надетых и снятых вещей, иконки инвентаря, многослойные карты городов, мира и подземелий) в Linux Debian через CLI/Python/Node.js.
---

# RPG World & Character Asset Forge

Используй этот навык, когда нужно сгенерировать, скачать или улучшить визуальные ассеты для 2D фэнтези-RPG в духе «Амулета Дракона» или «Мира Драконов» (персонажи, экипировка paper-doll, иконки лута, тайлсеты городов, зданий, природы и подземелий).

## 1. Подготовка окружения (Linux Debian / ARM64 / AndroPI)

Перед началом работы проверь наличие базовых утилит в терминале и при необходимости доустанови их:
```bash
which git python3 pip node npm || (apt-get update && apt-get install -y git python3 python3-pip python3-pil nodejs npm curl unzip)
```

Создай стандартную структуру папок проекта (если в запросе пользователя не указана иная):
```bash
mkdir -p ./game_assets/{characters_base,equipped_layers,inventory_icons,world_tiles,maps,buildings}
```

---

## 2. Генерация героев и послойной экипировки (Paper-Doll)

Для создания персонажей с анимациями (ходьба, удар, каст, стрельба, смерть) и разделения надетых вещей по слоям используй **LPC (Liberated Pixel Cup)**:

### Способ А: Через Python-библиотеку `lpc-character-mcp` (напрямую из консоли/скрипта)
1. Установи пакет и инициализируй базу предметов (занимает ~10 секунд):
   ```bash
   pip install lpc-character-mcp --break-system-packages 2>/dev/null || pip install lpc-character-mcp
   lpc-character-mcp --setup
   ```
2. Вызывай функции генерации через Python-скрипт напрямую, передавая `split=["item"]`, чтобы каждая надетая броня, шлем, плащ, щит и оружие сохранялись отдельным PNG-слоем поверх базовой болванки тела (стандартная сетка LPC: кадр `64x64`, ширина спрайт-листа `832px`).

### Способ Б: Прямой клон репозитория Universal LPC
Если нужен прямой доступ ко всем исходным слоям и консольному генератору на Node.js:
```bash
git clone --depth 1 https://github.com/liberatedpixelcup/Universal-LPC-Spritesheet-Character-Generator.git /tmp/lpc-gen
cd /tmp/lpc-gen && npm install --no-audit --no-fund
```
Разложи исходные PNG-слои из `/tmp/lpc-gen/spritesheets/` в `./game_assets/equipped_layers/` по подпапкам: `body`, `head`, `hair`, `torso`, `legs`, `feet`, `hands`, `shields`, `weapons`, `back` (плащи).

---

## 3. Генерация иконок снятых вещей (Инвентарь и Лут)

Чтобы у каждой надетой вещи была парная иконка для сумки, магазина и слотов куклы персонажа:

1. **Авто-вырезка иконок из слоёв экипировки (Python `PIL`):**
   Напиши и запусти Python-скрипт, который для каждого PNG в `./game_assets/equipped_layers/` вырезает кадр покоя спереди (`64x64`, координаты `x=0, y=640` в стандартной таблице LPC или `x=0, y=128`), обрезает пустые прозрачные поля через `image.getbbox()`, центрирует предмет на холсте `32x32` или `48x48` и сохраняет в `./game_assets/inventory_icons/` с тем же ID.
2. **Локальная пиксель-арт генерация недостающих предметов (`light-vp/pixelart-mcp`):**
   Для отрисовки уникальных колец, амулетов дракона, зелий, свитков, руды и сундуков в единой фэнтези-палитре без доступа к внешним API:
   ```bash
   git clone --depth 1 https://github.com/light-vp/pixelart-mcp.git /tmp/pixelart-mcp
   pip install -r /tmp/pixelart-mcp/requirements.txt --break-system-packages 2>/dev/null || pip install -r /tmp/pixelart-mcp/requirements.txt
   ```
   Импортируй модули рендера из `/tmp/pixelart-mcp` в Python для программного рендера спрайтов `16x16` и `32x32` с авто-шейдингом и контуром.
3. **Загрузка готовых CC0 мегапаков иконок:**
   Скачай с OpenGameArt / itch.io бесплатные CC0-наборы:
   - *16x16 Assorted RPG Icons (Shade)*: `https://opengameart.org/content/16x16-assorted-rpg-icons`
   - *Kyrise's Free 16x16 RPG Icon Pack (16x16, 32x32, 48x48)*: `https://opengameart.org/content/kyrises-free-16x16-rpg-icon-pack`
   - *RPG Arsenal 32x32 (LimeZu)*: `https://limezu.itch.io/rpg-arsenal`

---

## 4. Мир, города, здания и красивые многослойные карты

Никогда не генерируй плоские однослойные карты. Всегда собирай локации в **3 визуальных слоя** (JSON-формат Tiled или кастомный двумерный массив):

1. **Слой 1 (`ground` — Земля и автотайлинг):**
   - Трава, тропинки, городская брусчатка, каменный пол подземелий, вода и лава.
   - Используй 4-битный автотайлинг (битовая маска соседей Север/Восток/Юг/Запад) для плавных берегов, стен и поворотов дорог.
2. **Слой 2 (`objects` — Стены, здания и декор):**
   - Стены домов, двери, окна, факелы, бочки, наковальни у кузницы, прилавки на рынке, столы в таверне, сундуки, кости и ловушки в данжах.
   - Добавляй 15–20% процедурного мелкого декора (цветы, травинки, трещины на камне, мелкие камни) по детерминированному `seed` на проходимые клетки, чтобы мир выглядел насыщенным.
3. **Слой 3 (`overhead` — Крыши и кроны):**
   - Крыши зданий и верхушки деревьев рендерятся *поверх* спрайта игрока, чтобы персонаж мог заходить за постройки и под деревья.

### Инструменты для генерации карт и тайлсетов:
- **Процедурный генератор данжей и локаций (`Reldens Tile Map Generator`):**
  ```bash
  npm install @reldens/tile-map-generator --no-save
  ```
  *(Репозиторий: `https://github.com/damian-pastorini/tile-map-generator`)*. Используй его в Node.js-скрипте для генерации комнат, коридоров с гарантированной проходимостью (A*), расстановки дверей, лестниц и точек спавна мобов в JSON.
- **Бесплатные CC0 тайлсеты для мира, городов и подземелий:**
  - *0x72 DungeonTileset II*: `https://0x72.itch.io/dungeontileset-ii`
  - *Dungeon Tileset II Extended*: `https://nijikokun.itch.io/dungeontileset-ii-extended`
  - *Kenney Roguelike/RPG Pack (1,700+ тайлов)*: `https://opengameart.org/content/roguelikerpg-pack-1700-tiles`
  - *Kenney RPG Urban Kit*: `https://kenney-assets.itch.io/rpg-urban-kit`

---

## 5. Финализация и манифест ассетов

После генерации и скачивания всех файлов:
1. Создай единый индекс `./game_assets/assets_manifest.json`, связывающий каждый `item_id` с путями к:
   - `equipped_sprite` (PNG-слой надетой вещи на персонажа),
   - `inventory_icon` (PNG-иконка снятой вещи),
   - `frame_size` (`64x64` для героев, `16x16` или `32x32` для тайлов и иконок),
   - списком сгенерированных карт и слоёв.
2. Удали временные директории (`/tmp/lpc-gen`, `/tmp/pixelart-mcp`).
3. Выведи итоговый отчёт со статистикой собранных базовых тел, слоёв экипировки, иконок инвентаря, тайлсетов и карт.
