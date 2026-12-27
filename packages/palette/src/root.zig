//! Public API for Palette: a dependency-free retained UI package.

const std = @import("std");

pub const clock = @import("clock.zig");
pub const draw = @import("draw.zig");
pub const event = @import("event.zig");
pub const keyboard = @import("keyboard.zig");
pub const input_clipboard = @import("input/clipboard.zig");
pub const input_key = @import("input/key.zig");
pub const input_selection = @import("input/selection.zig");
pub const layout = @import("layout.zig");
pub const scroll = @import("scroll.zig");
pub const button_component = @import("components/button.zig");
pub const checkbox_component = @import("components/checkbox.zig");
pub const code_view_component = @import("components/code_view.zig");
pub const composer_prompt_component = @import("components/composer_prompt.zig");
pub const cascade_menu_component = @import("components/cascade_menu.zig");
pub const image_component = @import("components/image.zig");
pub const list_box_component = @import("components/list_box.zig");
pub const menu_component = @import("components/menu.zig");
pub const modal_component = @import("components/modal.zig");
pub const rich_picker_component = @import("components/rich_picker.zig");
pub const scroll_area_component = @import("components/scroll_area.zig");
pub const select_component = @import("components/select.zig");
pub const stepper_component = @import("components/stepper.zig");
pub const table_component = @import("components/table.zig");
pub const tabs_component = @import("components/tabs.zig");
pub const text_component = @import("components/text.zig");
pub const text_area_component = @import("components/text_area.zig");
pub const text_input_component = @import("components/text_input.zig");
pub const toolbar_component = @import("components/toolbar.zig");
pub const text_stack = @import("text.zig");
pub const text_layout = @import("text_layout.zig");
pub const virtual_list_component = @import("components/virtual_list.zig");

// Subsystems (dependency-free: pure Zig + OS interfaces; Vulkan is dlopen'ed at runtime).
/// Pure-Zig font engine: sfnt/CFF parsing, rasterizer, shaping-lite, fallback, discovery.
pub const font = @import("font/root.zig");
/// CPU vector canvas: anti-aliased path fills and strokes for small illustrations.
pub const vector = @import("vector.zig");
/// Pure-Zig PNG codec.
pub const image_codec = @import("image/root.zig");
/// Window system layer (pure-Zig Wayland client).
pub const platform = @import("platform/root.zig");
/// Vulkan renderer (dlopen), dma-buf targets, damage tracking.
pub const gpu = @import("gpu/root.zig");
/// High-level glue: shared GPU/font state + per-window renderer with frame pacing.
pub const app = @import("app.zig");
/// Font setup helpers (Verde-like role chains) and the `FontMetrics` adapter.
pub const fonts = @import("fonts.zig");

pub const Graphics = app.Graphics;
pub const GraphicsOptions = app.GraphicsOptions;
pub const WindowRenderer = app.WindowRenderer;
pub const Surface = app.WindowRenderer;
pub const RenderOutcome = app.Outcome;
pub const scaleBatch = app.scaleBatch;

pub const Event = event.Event;
pub const Color = draw.Color;
pub const Rect = draw.Rect;
pub const RenderBatch = draw.RenderBatch;
pub const TextureId = draw.TextureId;
pub const TextRun = draw.TextRun;
pub const FontRole = draw.FontRole;
pub const ButtonCallbacks = button_component.ButtonCallbacks;
pub const ButtonConfig = button_component.ButtonConfig;
pub const ButtonContentAlign = button_component.ButtonContentAlign;
pub const ButtonEvent = button_component.ButtonEvent;
pub const CheckboxCallbacks = checkbox_component.CheckboxCallbacks;
pub const CheckboxConfig = checkbox_component.CheckboxConfig;
pub const CheckboxEvent = checkbox_component.CheckboxEvent;
pub const CodeViewConfig = code_view_component.CodeViewConfig;
pub const ComposerPromptCallbacks = composer_prompt_component.ComposerPromptCallbacks;
pub const ComposerPromptConfig = composer_prompt_component.ComposerPromptConfig;
pub const ComposerPromptEvent = composer_prompt_component.ComposerPromptEvent;
pub const ComposerPromptIconSlot = composer_prompt_component.ComposerPromptIconSlot;
pub const ComposerPromptIconSlotRects = composer_prompt_component.ComposerPromptIconSlotRects;
pub const ComposerPromptInput = composer_prompt_component.ComposerPromptInput;
pub const ComposerPromptOptionLabelFn = composer_prompt_component.ComposerPromptOptionLabelFn;
pub const ComposerPromptOptionTarget = composer_prompt_component.ComposerPromptOptionTarget;
pub const ComposerPromptPart = composer_prompt_component.ComposerPromptPart;
pub const ComposerPromptSendState = composer_prompt_component.ComposerPromptSendState;
pub const CascadeMenuCallbacks = cascade_menu_component.CascadeMenuCallbacks;
pub const CascadeMenuChildCountFn = cascade_menu_component.ChildCountFn;
pub const CascadeMenuRowLeadingRenderFn = cascade_menu_component.RowLeadingRenderFn;
pub const CascadeMenuConfig = cascade_menu_component.CascadeMenuConfig;
pub const CascadeMenuEvent = cascade_menu_component.CascadeMenuEvent;
pub const CascadeMenuInput = cascade_menu_component.Input;
pub const CascadeMenuItemLabelFn = cascade_menu_component.ItemLabelFn;
pub const CascadeMenuRootPlacement = cascade_menu_component.RootPlacement;
pub const CascadeMenuStyle = cascade_menu_component.CascadeMenuStyle;
pub const CascadeMenuSubmenuPlacement = cascade_menu_component.SubmenuPlacement;
pub const IconButtonConfig = button_component.IconButtonConfig;
pub const ImageConfig = image_component.ImageConfig;
pub const ImageFit = image_component.ImageFit;
pub const ListBoxCallbacks = list_box_component.ListBoxCallbacks;
pub const ListBoxConfig = list_box_component.ListBoxConfig;
pub const ListBoxEvent = list_box_component.ListBoxEvent;
pub const MenuCallbacks = menu_component.MenuCallbacks;
pub const MenuConfig = menu_component.MenuConfig;
pub const MenuEvent = menu_component.MenuEvent;
pub const ModalCallbacks = modal_component.ModalCallbacks;
pub const ModalConfig = modal_component.ModalConfig;
pub const ModalEvent = modal_component.ModalEvent;
pub const ScrollAreaCallbacks = scroll_area_component.ScrollAreaCallbacks;
pub const ScrollAreaConfig = scroll_area_component.ScrollAreaConfig;
pub const ScrollAreaEvent = scroll_area_component.ScrollAreaEvent;
pub const RichPickerCallbacks = rich_picker_component.RichPickerCallbacks;
pub const RichPickerConfig = rich_picker_component.RichPickerConfig;
pub const RichPickerEvent = rich_picker_component.RichPickerEvent;
pub const RichPickerInput = rich_picker_component.Input;
pub const RichPickerItemTextFn = rich_picker_component.ItemTextFn;
pub const RichPickerPlacement = rich_picker_component.Placement;
pub const RichPickerRailIconRenderFn = rich_picker_component.RailIconRenderFn;
pub const RichPickerRowLeadingRenderFn = rich_picker_component.RowLeadingRenderFn;
pub const RichPickerSearchStyle = rich_picker_component.SearchStyle;
pub const RichPickerStyle = rich_picker_component.RichPickerStyle;
pub const SelectCallbacks = select_component.SelectCallbacks;
pub const SelectConfig = select_component.SelectConfig;
pub const SelectEvent = select_component.SelectEvent;
pub const SelectVariant = select_component.SelectVariant;
pub const StepperCallbacks = stepper_component.StepperCallbacks;
pub const StepperConfig = stepper_component.StepperConfig;
pub const StepperEvent = stepper_component.StepperEvent;
pub const StepperInput = stepper_component.Input;
pub const StepperStepTextFn = stepper_component.StepTextFn;
pub const StepperStyle = stepper_component.StepperStyle;
pub const TabsCallbacks = tabs_component.TabsCallbacks;
pub const TabsConfig = tabs_component.TabsConfig;
pub const TabsEvent = tabs_component.TabsEvent;
pub const TableCallbacks = table_component.TableCallbacks;
pub const TableConfig = table_component.TableConfig;
pub const TableEvent = table_component.TableEvent;
pub const Text = text_component.Text;
pub const TextCallbacks = text_component.TextCallbacks;
pub const TextEvent = text_component.TextEvent;
pub const RichTextSpan = text_component.RichSpan;
pub const TextArea = text_area_component.TextArea;
pub const TextAreaAction = text_area_component.TextAreaAction;
pub const TextAreaCallbacks = text_area_component.TextAreaCallbacks;
pub const TextAreaConfig = text_area_component.TextAreaConfig;
pub const TextAreaEvent = text_area_component.TextAreaEvent;
pub const TextAreaKey = text_area_component.Key;
pub const TextInputAction = text_input_component.TextInputAction;
pub const TextInputCallbacks = text_input_component.TextInputCallbacks;
pub const TextInputConfig = text_input_component.TextInputConfig;
pub const TextInputEvent = text_input_component.TextInputEvent;
pub const TextInputStyle = text_input_component.TextInputStyle;
pub const ToolbarConfig = toolbar_component.ToolbarConfig;
pub const ToolbarItem = toolbar_component.ToolbarItem;
pub const VirtualListCallbacks = virtual_list_component.VirtualListCallbacks;
pub const VirtualListConfig = virtual_list_component.VirtualListConfig;
pub const VirtualListEvent = virtual_list_component.VirtualListEvent;
pub const VirtualListItemLabelFn = virtual_list_component.ItemLabelFn;
pub const VirtualListRowHeightFn = virtual_list_component.RowHeightFn;
pub const ClipboardCallbacks = input_clipboard;
pub const Key = input_key;
pub const Layout = layout;
pub const LayoutAlign = layout.Align;
pub const LayoutBox = layout.Box;
pub const LayoutEdges = layout.Edges;
pub const LayoutFlexConfig = layout.FlexConfig;
pub const LayoutFlexDirection = layout.FlexDirection;
pub const LayoutFlexItem = layout.FlexItem;
pub const LayoutGridConfig = layout.GridConfig;
pub const LayoutGridItem = layout.GridItem;
pub const LayoutJustify = layout.Justify;
pub const LayoutTrack = layout.Track;
pub const FontAdvance = text_layout.Advance;
pub const FontAdvanceFn = text_layout.AdvanceFn;
pub const FontMetrics = text_layout.FontMetrics;
pub const TextFontFace = text_stack.FontFace;
pub const TextGlyphPlacement = text_stack.GlyphPlacement;
pub const TextMetrics = text_stack.Metrics;
pub const TextLayout = text_layout;
pub const TextStack = text_stack;
pub const ScrollState = scroll;
pub const SelectionRange = input_selection.Range;
pub const SelectionState = input_selection;

/// Creates a retained code viewer with comptime styling.
pub fn codeView(comptime config: CodeViewConfig) type {
    return code_view_component.CodeView(config);
}

/// Creates a retained diff viewer with comptime styling.
pub fn diffView(comptime config: CodeViewConfig) type {
    return code_view_component.DiffView(config);
}

/// Creates a renderer-neutral command prompt/composer visual model.
pub fn composerPrompt(comptime config: ComposerPromptConfig) type {
    return composer_prompt_component.ComposerPrompt(config);
}

/// Creates a retained nested popup menu with child submenus.
pub fn cascadeMenu(comptime config: CascadeMenuConfig) type {
    return cascade_menu_component.CascadeMenu(config);
}

/// Creates a retained button with comptime styling.
pub fn button(comptime config: ButtonConfig) type {
    return button_component.Button(config);
}

/// Creates a retained icon button with comptime styling.
pub fn iconButton(comptime config: IconButtonConfig) type {
    return button_component.IconButton(config);
}

/// Creates a retained image component with comptime styling.
pub fn image(comptime config: ImageConfig) type {
    return image_component.Image(config);
}

/// Creates a retained checkbox with comptime styling.
pub fn checkbox(comptime config: CheckboxConfig) type {
    return checkbox_component.Checkbox(config);
}

/// Creates a retained toggle with comptime styling.
pub fn toggle(comptime config: checkbox_component.ToggleConfig) type {
    return checkbox_component.Toggle(config);
}

/// Creates a retained listbox with comptime styling.
pub fn listBox(comptime config: ListBoxConfig) type {
    return list_box_component.ListBox(config);
}

/// Creates a retained popup menu with comptime styling.
pub fn menu(comptime config: MenuConfig) type {
    return menu_component.Menu(config);
}

/// Creates a retained modal with comptime styling.
pub fn modal(comptime config: ModalConfig) type {
    return modal_component.Modal(config);
}

/// Creates a retained rich picker popover (search, groups, descriptions, badges).
pub fn richPicker(comptime config: RichPickerConfig) type {
    return rich_picker_component.RichPicker(config);
}

/// Creates a retained select/dropdown with comptime styling.
pub fn select(comptime config: SelectConfig) type {
    return select_component.Select(config);
}

/// Creates a retained stepped control (ordered options as visible steps).
pub fn stepper(comptime config: StepperConfig) type {
    return stepper_component.Stepper(config);
}

/// Creates a retained table with comptime styling.
pub fn table(comptime config: TableConfig) type {
    return table_component.Table(config);
}

/// Creates a retained scroll area with comptime styling.
pub fn scrollArea(comptime config: ScrollAreaConfig) type {
    return scroll_area_component.ScrollArea(config);
}

/// Creates a retained tab strip with comptime styling.
pub fn tabs(comptime config: TabsConfig) type {
    return tabs_component.Tabs(config);
}

/// Creates a retained text label type with comptime styling.
pub fn text(comptime config: text_component.TextConfig) type {
    return text_component.Text(config);
}

/// Creates a retained horizontal toolbar layout helper.
pub fn toolbar(comptime config: ToolbarConfig) type {
    return toolbar_component.Toolbar(config);
}

/// Creates a retained virtualized scroll list with runtime bounds.
pub fn virtualList(comptime config: VirtualListConfig) type {
    return virtual_list_component.VirtualList(config);
}

/// Creates a retained single-line text input with comptime styling.
pub fn textInput(comptime config: TextInputConfig) type {
    return text_input_component.TextInput(config);
}

/// Creates a retained text-area type with comptime styling.
pub fn textArea(comptime config: TextAreaConfig) type {
    return text_area_component.TextArea(config);
}

test {
    _ = draw;
    _ = event;
    _ = keyboard;
    _ = clock;
    _ = input_clipboard;
    _ = input_key;
    _ = input_selection;
    _ = layout;
    _ = scroll;
    _ = button_component;
    _ = checkbox_component;
    _ = code_view_component;
    _ = composer_prompt_component;
    _ = cascade_menu_component;
    _ = image_component;
    _ = list_box_component;
    _ = menu_component;
    _ = modal_component;
    _ = rich_picker_component;
    _ = scroll_area_component;
    _ = select_component;
    _ = stepper_component;
    _ = table_component;
    _ = tabs_component;
    _ = text_component;
    _ = text_area_component;
    _ = text_input_component;
    _ = toolbar_component;
    _ = text_stack;
    _ = text_layout;
    _ = virtual_list_component;
    _ = app;
    if (@import("builtin").os.tag == .windows) _ = @import("app_win32.zig");
    _ = fonts;
    _ = vector;
    // Subsystem unit tests run from their own roots (test-font, test-gpu, test-wayland,
    // test-image) because some need build options; here we only check the exports resolve.
    _ = font.Collection;
    _ = font.discovery;
    _ = image_codec.loadFromMemory;
    _ = platform.App;
    _ = gpu.Renderer;
}
