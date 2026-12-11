//! Nested MCP schemas. Keep the form typed so providers never have to encode
//! a second layer of JSON inside a string argument.
const string = .{ .type = "string" };
const boolean = .{ .type = "boolean" };
const ids = .{ .type = "array", .items = string, .uniqueItems = true };
const identifier = .{ .type = "string", .pattern = "^[a-zA-Z0-9._:-]{1,64}$" };
const option = .{
    .type = "object",
    .properties = .{
        .id = identifier,
        .label = string,
        .description = string,
        .recommended = boolean,
    },
    .required = &.{ "id", "label" },
    .additionalProperties = false,
};
pub const question = .{
    .type = "object",
    .properties = .{
        .id = identifier,
        .question = string,
        .kind = .{ .type = "string", .@"enum" = &.{ "single", "multi", "yes_no", "text" } },
        .options = .{ .type = "array", .items = option, .maxItems = 10, .description = "Supply 2-10 choices for single or multi. Omit for text or yes_no (implicit yes and no)." },
        .allow_other = boolean,
        .default = ids,
    },
    .required = &.{ "id", "question", "kind" },
    .additionalProperties = false,
};
pub const answer = .{
    .type = "object",
    .properties = .{ .id = identifier, .selected = ids, .other = string, .text = string },
    .required = &.{"id"},
    .additionalProperties = false,
};
