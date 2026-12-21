//! Active and archived project collection ownership.

const std = @import("std");
const project = @import("project.zig");

pub const State = struct {
    projects: std.ArrayList(project.Project) = .empty,
    archived_projects: std.ArrayList(project.Project) = .empty,
    selected_index: usize = 0,
    next_project_number: usize = 4,
    show_creator: bool = false,
};

/// Callers must ensure at least one project exists (or use
/// `currentProjectOrNull`). A stale selection past the end clamps to the
/// last project instead of indexing out of bounds.
pub fn currentProject(self: anytype) *const project.Project {
    const projects = self.project_controller.projects.items;
    return &projects[clampedSelectedIndex(self.project_controller.selected_index, projects.len)];
}

pub fn currentProjectMutable(self: anytype) *project.Project {
    const projects = self.project_controller.projects.items;
    return &projects[clampedSelectedIndex(self.project_controller.selected_index, projects.len)];
}

/// Selected project, or null when no workspace exists yet (a fresh install).
pub fn currentProjectOrNull(self: anytype) ?*const project.Project {
    const projects = self.project_controller.projects.items;
    if (projects.len == 0) return null;
    return &projects[clampedSelectedIndex(self.project_controller.selected_index, projects.len)];
}

fn clampedSelectedIndex(selected_index: usize, count: usize) usize {
    return @min(selected_index, count -| 1);
}
