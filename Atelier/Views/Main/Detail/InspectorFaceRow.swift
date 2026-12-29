import SwiftUI

/// Una cara de la foto en el inspector: al pulsarla abre su persona o su grupo.
struct InspectorFaceRow: View {
    let face: FaceObservation
    let person: Person?
    /// Caras de la misma persona o del mismo grupo, contando esta.
    let relatedCount: Int
    let persons: [Person]
    let assetRepo: AssetRepository
    let thumbnailService: ThumbnailService
    let onOpen: () -> Void
    let onAssign: (Person) -> Void
    let onUnassign: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    FaceThumbnailView(
                        face: face, assetRepo: assetRepo, thumbnailService: thumbnailService, size: 44
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(person == nil ? "Ver en Administrar caras" : "Administrar a \(title)")

            Menu {
                Section(person == nil ? "Asignar a" : "Cambiar a") {
                    ForEach(persons.filter { $0.id != person?.id }, id: \.id) { other in
                        Button(other.name) { onAssign(other) }
                    }
                }
                if person != nil {
                    Divider()
                    Button("Desasignar", role: .destructive, action: onUnassign)
                }
            } label: {
                Label("Asignar cara", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(persons.isEmpty)
        }
        .padding(6)
        .background(
            .primary.opacity(isHovering ? 0.08 : 0),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .onHover { isHovering = $0 }
    }

    private var title: String {
        if let person { return person.name }
        return face.clusterId != nil && relatedCount > 1 ? "Grupo sin nombre" : "Sin asignar"
    }

    private var subtitle: String {
        if person != nil { return "\(relatedCount) cara\(relatedCount == 1 ? "" : "s")" }
        if face.clusterId == nil { return "Sin agrupar" }
        return relatedCount > 1 ? "\(relatedCount) caras similares" : "Sin caras similares"
    }
}
