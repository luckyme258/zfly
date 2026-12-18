//! 场景节点 `hit_id` 的号段表。**例外条款**：240–242（`tb_btn_base` 起三位）
//! 是全局保留的窗口三按钮号段，框架点击分派直接把它映射到 `windowCmd`，
//! 产品在 `takeover` 模式自己画标题栏时就用这三个 id。其余号段是框架 demo 自用，
//! 产品照同样的口径另开一张表即可（号段只在本进程内唯一就行）。
//! 产品给自己节点编 id 时，照这个口径另开一张表就行（号段只在本进程内唯一即可）。
//!
//! 约定：1-99 输入框/组合串、200-299 菜单与浮层、240 起标题栏按钮、900+ 模态页、
//! 1000+ 列表行与卡片。

pub const row_base: u32 = 100;
pub const menu_btn: u32 = 200;
pub const menu_item_base: u32 = 210;
pub const menu_bg: u32 = 220;
pub const tb_btn_base: u32 = 240;
pub const scroll_thumb: u32 = 250;
pub const scroll_track: u32 = 251;
pub const edit: u32 = 260;
/// demo 卡片里那个"开始运行"按钮（键盘焦点要能落到它上面）
pub const run_btn: u32 = 261;
/// 第十六批：文件对话框验收页的两个按钮
pub const open_btn: u32 = 262;
pub const save_btn: u32 = 263;
/// 第十七批：动画验收页的启动按钮
pub const anim_btn: u32 = 264;
pub const ctx_bg: u32 = 270;
pub const ctx_item_base: u32 = 271;
/// demo 虚拟列表的滚动条（轨道 / 滑块）
pub const vl_track: u32 = 300;
pub const vl_thumb: u32 = 301;
/// 表格验收页：行 8 个、表头 4 个（点=排序）、格内勾选框 8 个、列分隔线 4 个、底部横条
pub const tbl_row_base: u32 = 350;
pub const tbl_head_base: u32 = 310;
pub const tbl_check_base: u32 = 320;
pub const tbl_div_base: u32 = 330;
pub const tbl_h_track: u32 = 340;
pub const tbl_h_thumb: u32 = 341;
