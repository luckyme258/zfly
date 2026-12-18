//! 控件集（开张）：消费方复用的「画一遍就完事」的小件。
//!
//! 设计口径和框架一致：
//! - 控件是**纯函数**——给定数据就画，不持有跨帧状态，不吞事件；
//! - 命中一律靠 `Node.hit_id` + `ViewHook.on_event` 的 `click(sid)`，控件不自己判点击；
//! - 颜色 / 尺寸 / 字重全部由调用方传（不从主题里取字段名），框架不绑任何产品语义；
//! - 每个控件都把「样式 + 交互态 → 这一帧该画成什么样」抽成 `resolve()` 纯函数，
//!   所以不用起窗就能单测；`draw()` 只做「按 Look 建节点」。

pub const button = @import("button.zig");
pub const Button = button.Button;
pub const ButtonStyle = button.Style;

pub const toggle = @import("toggle.zig");
pub const Toggle = toggle.Toggle;
pub const ToggleStyle = toggle.Style;
/// MyGo 里 `coreSwitch` 就是 `toggle()` 套一个外观，所以 `Switch` 是 `Toggle` 的别名：
/// 同一个控件，两个名字，不另开一份实现。
pub const Switch = toggle.Toggle;

pub const segmented = @import("segmented.zig");
pub const Segmented = segmented.Segmented;
pub const SegmentedStyle = segmented.Style;

pub const toast = @import("toast.zig");
pub const Toast = toast.Toast;
pub const ToastStyle = toast.Style;

pub const row = @import("row.zig");
pub const Row = row.Row;
pub const RowStyle = row.Style;

pub const modal = @import("modal.zig");
pub const Modal = modal.Modal;
pub const ModalStyle = modal.Style;

pub const select = @import("select.zig");
pub const SelectField = select.Field;
pub const SelectList = select.List;
pub const SelectStyle = select.Style;

pub const textfield = @import("textfield.zig");
pub const TextField = textfield.TextField;
pub const TextFieldStyle = textfield.Style;

pub const textarea = @import("textarea.zig");
pub const TextArea = textarea.TextArea;
pub const TextAreaStyle = textarea.Style;

pub const tooltip = @import("tooltip.zig");
pub const Tooltip = tooltip.Tooltip;
pub const TooltipStyle = tooltip.Style;

pub const checkbox = @import("checkbox.zig");
pub const Checkbox = checkbox.Checkbox;
pub const CheckboxStyle = checkbox.Style;
pub const CheckState = checkbox.CheckState;

pub const radio = @import("radio.zig");
pub const Radio = radio.Radio;
pub const RadioStyle = radio.Style;

pub const slider = @import("slider.zig");
pub const Slider = slider.Slider;
pub const SliderStyle = slider.Style;

pub const progress = @import("progress.zig");
pub const Progress = progress.Progress;
pub const ProgressStyle = progress.Style;

pub const focusring = @import("focusring.zig");
pub const FocusRingStyle = focusring.Style;

pub const tabs = @import("tabs.zig");
pub const Tabs = tabs.Tabs;
pub const TabsStyle = tabs.Style;

pub const listnav = @import("listnav.zig");

pub const focuschain = @import("focuschain.zig");
pub const FocusChain = focuschain.Chain;

pub const spatial = @import("spatial.zig");
pub const SpatialDir = spatial.Dir;

pub const menu = @import("menu.zig");
pub const MenuItem = menu.Item;
pub const MenuStyle = menu.Style;

pub const popover = @import("popover.zig");
pub const PopoverStyle = popover.Style;
pub const PopoverSide = popover.Side;

pub const table = @import("table.zig");
pub const Table = table.Table;
pub const TableColumn = table.Column;
pub const TableRow = table.Row;
pub const TableStyle = table.Style;

pub const vlist = @import("vlist.zig");
pub const VirtualList = vlist.VirtualList;
pub const VirtualListStyle = vlist.Style;
pub const VirtualRange = vlist.Range;

pub const scrollbar = @import("scrollbar.zig");
pub const Scrollbar = scrollbar.Bar;
pub const ScrollbarStyle = scrollbar.Style;
pub const ScrollbarState = scrollbar.State;

pub const candidates = @import("candidates.zig");
pub const CandidateBar = candidates.Bar;
pub const CandidateStyle = candidates.Style;

test {
    _ = button;
    _ = toggle;
    _ = segmented;
    _ = row;
    _ = toast;
    _ = modal;
    _ = select;
    _ = textfield;
    _ = textarea;
    _ = tooltip;
    _ = checkbox;
    _ = radio;
    _ = slider;
    _ = progress;
    _ = focusring;
    _ = tabs;
    _ = listnav;
    _ = focuschain;
    _ = spatial;
    _ = menu;
    _ = popover;
    _ = table;
    _ = vlist;
    _ = scrollbar;
    _ = candidates;
}
