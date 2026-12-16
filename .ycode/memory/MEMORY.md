<!-- 2026-12-16 07:39:05 -->
YCODE wrapDescLines CJK 越界修复（7faf889）：老实现 text_buf[512] 按 max_w 字节切 8 槽但换行判定/memcpy 长度用 visualWidth 列数——CJK（2列/3字节）导致槽内覆写和越出 text_buf（static 越界写→UB→/project-settings 菜单 Enter 卡死）。新实现：槽按字节、换行比较字节、超长词截断、max_w clamp 保证 8 槽总在 buffer 内。教训：凡"宽度 vs 字节"混用的 memcpy 都是隐患；renderSettingsView/renderProjSettingsView 共用此函数
