--[[
  locale/ru.lua -- Russian text for render.lua

  One file per language, named by its code (ru.lua, de.lua, ...). It is
  picked from LC_ALL, LC_MESSAGES or LANG; with no file for the language
  the panel stays in English. To add a language, copy this file and
  translate the right-hand sides; anything missing stays in English.
--]]

return {
    -- fan gauge
    ['%.0fRPM'] = '%.0f об/мин',
    ['COOLANT'] = 'ОХЛАЖДЕНИЕ',
    -- weather (weather.sh asks wttr.in for metric units in Russian)
    ['\194\176F'] = '\194\176C',
    -- system bars
    ['CPU'] = 'ЦП',
    ['GPU'] = 'ГП',
    ['RAM'] = 'ПАМЯТЬ',
    ['DISK'] = 'ДИСК',
    -- moon
    ['New Moon'] = 'Новолуние',
    ['Waxing Crescent'] = 'Растущий серп',
    ['First Quarter'] = 'Первая четверть',
    ['Waxing Gibbous'] = 'Растущая луна',
    ['Full Moon'] = 'Полнолуние',
    ['Waning Gibbous'] = 'Убывающая луна',
    ['Last Quarter'] = 'Последняя четверть',
    ['Waning Crescent'] = 'Убывающий серп',
    ['%d%% ILLUMINATED'] = 'ОСВЕЩЕНО %d%%',
    ['FULL IN %dD'] = 'ДО ПОЛНОЛУНИЯ %d ДН.',
    ['NEW IN %dD'] = 'ДО НОВОЛУНИЯ %d ДН.',
    -- calendar
    ['January'] = 'Январь', ['February'] = 'Февраль', ['March'] = 'Март',
    ['April'] = 'Апрель', ['May'] = 'Май', ['June'] = 'Июнь',
    ['July'] = 'Июль', ['August'] = 'Август', ['September'] = 'Сентябрь',
    ['October'] = 'Октябрь', ['November'] = 'Ноябрь', ['December'] = 'Декабрь',
    ['Mo'] = 'Пн', ['Tu'] = 'Вт', ['We'] = 'Ср', ['Th'] = 'Чт',
    ['Fr'] = 'Пт', ['Sa'] = 'Сб', ['Su'] = 'Вс',
}
