import Foundation
import ReqlingKit

enum AppSheet: Identifiable, Hashable {
    case newProject
    /// A Postman collection or an OpenAPI document, as a new project.
    case importProject
    case environments(ProjectID)
    case projectSettings(ProjectID)
    case batchRun(BatchRunScope)
    /// Before a project is first shared: the Global variables it uses, offered to copy into its Default; the share sheet
    /// then opens beside where Share… was chosen.
    case shareProject(ProjectID, from: ShareOrigin)
    /// A message or event too long to show whole on its timeline.
    case timelineItem(TimelineItem, isCacheShortened: Bool)

    var id: Self {
        self
    }
}
