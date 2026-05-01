package ws

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"

	gojson "github.com/goccy/go-json"
	protocol "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/service"
)

type Handler struct {
	logger                *slog.Logger
	deviceLocationService service.DeviceLocationService
	deviceService         service.DeviceService
	userService           service.UserService
	groupService          service.GroupService
	groupMessagesService  service.GroupMessagesService
	directService         service.DirectService
	contactService        service.ContactService
}

func NewHandler(
	logger *slog.Logger,
	deviceLocationService service.DeviceLocationService,
	deviceService service.DeviceService,
	userService service.UserService,
	groupService service.GroupService,
	groupMessagesService service.GroupMessagesService,
	directService service.DirectService,
	contactService service.ContactService,
) *Handler {
	return &Handler{
		logger:                logger,
		deviceLocationService: deviceLocationService,
		deviceService:         deviceService,
		userService:           userService,
		groupService:          groupService,
		groupMessagesService:  groupMessagesService,
		directService:         directService,
		contactService:        contactService,
	}
}

// HandleMessage routes an inbound frame. Most handlers operate on the
// caller's userId (identity-scoped work — groups, chat, directs), while
// a few — persist_location and update_device_name — are still bound to
// the specific physical device that sent the frame.
func (h *Handler) HandleMessage(ctx context.Context, userId string, deviceId string, msg protocol.MessageIn, hub *Hub) *protocol.MessageOut {
	switch msg.Type {
	case protocol.PersistLocationInType:
		return h.persistLocation(ctx, userId, deviceId, msg.Data, hub)
	case protocol.CreateGroupInType:
		return h.createGroup(ctx, userId, msg.Data, hub)
	case protocol.JoinGroupInType:
		return h.joinGroup(ctx, userId, msg.Data, hub)
	case protocol.GetGroupsInType:
		return h.getGroups(ctx, userId, msg.Data)
	case protocol.SearchGroupsInType:
		return h.searchGroups(ctx, userId, msg.Data)
	case protocol.GroupDevicesLocationsInType:
		return h.groupDevicesLocations(ctx, userId, msg.Data, hub)
	case protocol.CreateGroupMessageInType:
		return h.createGroupMessage(ctx, userId, msg.Data, hub)
	case protocol.GetGroupMessagesInType:
		return h.getGroupMessages(ctx, userId, msg.Data, hub)
	case protocol.IsPublicIdAvailableInType:
		return h.isPublicIdAvailable(ctx, msg.Data)
	case protocol.UpdateDeviceNameInType:
		return h.updateDeviceName(ctx, deviceId, msg.Data)
	case protocol.UpdateUserNameInType:
		return h.updateUserName(ctx, userId, msg.Data)
	case protocol.UpdateUserColorInType:
		return h.updateUserColor(ctx, userId, msg.Data)
	case protocol.GetDeviceLocationHistoryInType:
		return h.getDeviceLocationHistory(ctx, userId, msg.Data)
	case protocol.OpenDirectConversationInType:
		return h.openDirectConversation(ctx, userId, msg.Data)
	case protocol.GetDirectConversationsInType:
		return h.getDirectConversations(ctx, userId, msg.Data)
	case protocol.GetDirectMessagesInType:
		return h.getDirectMessages(ctx, userId, msg.Data)
	case protocol.SendDirectMessageInType:
		return h.sendDirectMessage(ctx, userId, msg.Data, hub)
	case protocol.MarkDirectReadInType:
		return h.markDirectRead(ctx, userId, msg.Data, hub)
	case protocol.MarkGroupReadInType:
		return h.markGroupRead(ctx, userId, msg.Data)
	case protocol.LeaveGroupInType:
		return h.leaveGroup(ctx, userId, msg.Data, hub)
	case protocol.AddContactInType:
		return h.addContact(ctx, userId, msg.Data)
	case protocol.AddContactByUserIdInType:
		return h.addContactByUserId(ctx, userId, msg.Data)
	case protocol.RemoveContactInType:
		return h.removeContact(ctx, userId, msg.Data)
	case protocol.AcceptContactRequestInType:
		return h.acceptContactRequest(ctx, userId, msg.Data)
	case protocol.DeclineContactRequestInType:
		return h.declineContactRequest(ctx, userId, msg.Data)
	case protocol.GetContactsInType:
		return h.getContacts(ctx, userId, msg.Data)
	case protocol.SetContactLocationHiddenInType:
		return h.setContactLocationHidden(ctx, userId, msg.Data)
	case protocol.SearchUsersInType:
		return h.searchUsers(ctx, userId, msg.Data)
	case protocol.SubscribeDeviceLocationInType:
		return h.subscribeDeviceLocation(ctx, userId, msg.Data, hub)
	case protocol.UnsubscribeDeviceLocationInType:
		return h.unsubscribeDeviceLocation(ctx, userId, msg.Data, hub)
	default:
		return asError("unknown message type: " + string(msg.Type))
	}
}

func (h *Handler) persistLocation(ctx context.Context, ownerUserId, deviceId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.LocationPersistIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid persist_location data")
	}

	result, err := h.deviceLocationService.PersistLocations(ctx, deviceId, in)
	if err != nil {
		h.logger.Error("persist_location failed", slog.Any("error", err))
		return asError("failed to persist locations")
	}

	// Fan the freshest point to every user who has an open
	// subscribe_device_location for this device. Skip the dispatch
	// entirely when there are no subscribers (hot path).
	h.fanOutDeviceLocation(ctx, ownerUserId, deviceId, hub)

	return marshalOut(protocol.PersistLocationOutType, result)
}

// fanOutDeviceLocation is the persist_location push hook. It reads
// the latest stored point (so broadcast data matches what every future
// reader would see), filters subscribers by the owner's
// contacts.location_hidden setting, and fans the
// device_location_update frame to the survivors. Best-effort — logs
// and swallows errors so a blip never fails the persist call.
func (h *Handler) fanOutDeviceLocation(ctx context.Context, ownerUserId, deviceId string, hub *Hub) {
	subscribers := hub.GetDeviceSubscribers(deviceId)
	if len(subscribers) == 0 {
		return
	}
	latest, err := h.deviceLocationService.GetLatestByDeviceId(ctx, deviceId)
	if err != nil || latest == nil {
		if err != nil {
			h.logger.Warn("device_location_update latest fetch failed",
				slog.String("device_id", deviceId), slog.Any("error", err))
		}
		return
	}
	// Owner is always notified (their own other devices / self-track).
	// Non-owner subscribers pass through the hide gate.
	recipients := make([]string, 0, len(subscribers))
	for _, uid := range subscribers {
		if uid == ownerUserId {
			recipients = append(recipients, uid)
			continue
		}
		hidden, err := h.contactService.IsLocationHidden(ctx, ownerUserId, uid)
		if err != nil {
			h.logger.Warn("device_location_update hidden check failed",
				slog.Any("error", err))
			continue
		}
		if hidden {
			continue
		}
		recipients = append(recipients, uid)
	}
	if len(recipients) == 0 {
		return
	}
	out := marshalOut(protocol.DeviceLocationUpdateOutType,
		protocol.DeviceLocationUpdateOut{Location: *latest})
	if out == nil {
		return
	}
	hub.SendToUsers(recipients, *out)
}

func (h *Handler) createGroup(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.CreateGroupIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid create_group data")
	}

	result, err := h.groupService.Create(ctx, userId, in)
	if err != nil {
		h.logger.Error("create_group failed", slog.Any("error", err))
		return asError(err.Error())
	}

	hub.TrackGroupMembership(userId, result.Group.Id)
	return marshalOut(protocol.CreateGroupOutType, result)
}

func (h *Handler) joinGroup(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.JoinGroupIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid join_group data")
	}

	result, err := h.groupService.Join(ctx, userId, in)
	if err != nil {
		h.logger.Error("join_group failed", slog.Any("error", err))
		return asError("failed to join group")
	}

	hub.TrackGroupMembership(userId, in.GroupId)
	return marshalOut(protocol.JoinGroupOutType, result)
}

func (h *Handler) getGroups(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.GetGroupsIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid get_groups data")
	}

	result, err := h.groupService.GetAllByUserId(ctx, userId, in)
	if err != nil {
		h.logger.Error("get_groups failed", slog.Any("error", err))
		return asError("failed to get groups")
	}

	return marshalOut(protocol.GetGroupsOutType, result)
}

func (h *Handler) searchUsers(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.SearchUsersIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid search_users data")
	}

	result, err := h.userService.SearchUsers(ctx, userId, in)
	if err != nil {
		h.logger.Error("search_users failed", slog.Any("error", err))
		return asError("failed to search users")
	}

	return marshalOut(protocol.SearchUsersOutType, result)
}

func (h *Handler) searchGroups(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.SearchGroupsIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid search_groups data")
	}

	result, err := h.groupService.SearchGroups(ctx, userId, in)
	if err != nil {
		h.logger.Error("search_groups failed", slog.Any("error", err))
		return asError("failed to search groups")
	}

	return marshalOut(protocol.SearchGroupsOutType, result)
}

func (h *Handler) groupDevicesLocations(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.GroupDevicesLocationsIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid group_devices_locations data")
	}

	if err := h.checkGroupMembership(ctx, hub, userId, in.GroupId); err != nil {
		return asError(err.Error())
	}

	result, err := h.deviceLocationService.GetLatestByGroupId(ctx, userId, in)
	if err != nil {
		h.logger.Error("group_devices_locations failed", slog.Any("error", err))
		return asError("failed to get device locations")
	}

	return marshalOut(protocol.GroupDevicesLocationsOutType, result)
}

func (h *Handler) createGroupMessage(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.CreateGroupMessageIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid create_group_message data")
	}

	if err := h.checkGroupMembership(ctx, hub, userId, in.GroupId); err != nil {
		return asError(err.Error())
	}

	result, err := h.groupMessagesService.Create(ctx, userId, in)
	if err != nil {
		h.logger.Error("create_group_message failed", slog.Any("error", err))
		return asError(err.Error())
	}

	hub.BroadcastGroup(result)
	return nil
}

func (h *Handler) getGroupMessages(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.GetGroupMessagesIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid get_group_messages data")
	}

	if err := h.checkGroupMembership(ctx, hub, userId, in.GroupId); err != nil {
		return asError(err.Error())
	}

	result, err := h.groupMessagesService.GetAllByGroupId(ctx, in)
	if err != nil {
		h.logger.Error("get_group_messages failed", slog.Any("error", err))
		return asError("failed to get messages")
	}

	return marshalOut(protocol.GetGroupMessagesOutType, result)
}

func (h *Handler) isPublicIdAvailable(ctx context.Context, data json.RawMessage) *protocol.MessageOut {
	var in protocol.IsPublicIdAvailableIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid is_public_id_available data")
	}

	result, err := h.groupService.IsPublicIdAvailable(ctx, in.PublicId)
	if err != nil {
		h.logger.Error("is_public_id_available failed", slog.Any("error", err))
		return asError("failed to check public id")
	}

	return marshalOut(protocol.IsPublicIdAvailableOutType, result)
}

func (h *Handler) updateDeviceName(ctx context.Context, deviceId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.UpdateDeviceNameIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid update_device_name data")
	}

	name := in.Name
	if len(name) == 0 {
		name = deviceId
	}
	if len(name) > 64 {
		name = name[:64]
	}

	if err := h.deviceService.UpdateName(ctx, deviceId, name); err != nil {
		h.logger.Error("update_device_name failed", slog.Any("error", err))
		return asError("failed to update device name")
	}

	return marshalOut(protocol.UpdateDeviceNameOutType, protocol.UpdateDeviceNameOut{Name: name})
}

func (h *Handler) updateUserName(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.UpdateUserNameIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid update_user_name data")
	}

	name := in.Name
	if len(name) == 0 {
		name = userId
	}
	if len(name) > 64 {
		name = name[:64]
	}

	if err := h.userService.UpdateName(ctx, userId, name); err != nil {
		h.logger.Error("update_user_name failed", slog.Any("error", err))
		return asError("failed to update user name")
	}

	return marshalOut(protocol.UpdateUserNameOutType, protocol.UpdateUserNameOut{Name: name})
}

func (h *Handler) updateUserColor(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.UpdateUserColorIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid update_user_color data")
	}

	color := in.Color
	if len(color) != 7 || color[0] != '#' {
		return asError("invalid color format, expected #RRGGBB")
	}

	if err := h.userService.UpdateColor(ctx, userId, color); err != nil {
		h.logger.Error("update_user_color failed", slog.Any("error", err))
		return asError("failed to update user color")
	}

	return marshalOut(protocol.UpdateUserColorOutType, protocol.UpdateUserColorOut{Color: color})
}

func (h *Handler) getDeviceLocationHistory(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.GetDeviceLocationHistoryIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid get_device_location_history data")
	}

	// Auth gate — mirrors subscribe_device_location. Without this, any
	// authenticated user with a deviceId could pull another user's full
	// trail (pending contacts, strangers, ex-contacts) straight from the
	// database. Self, group-mates and accepted+visible contacts are OK.
	dev, err := h.deviceService.FindById(ctx, in.DeviceId)
	if err != nil {
		h.logger.Error("get_device_location_history find device failed",
			slog.String("device_id", in.DeviceId), slog.Any("error", err))
		return asError("device not found")
	}
	if dev == nil {
		return asError("device not found")
	}
	allowed, err := h.canViewDeviceOf(ctx, userId, dev.UserId)
	if err != nil {
		h.logger.Error("get_device_location_history auth check failed",
			slog.Any("error", err))
		return asError("history denied")
	}
	if !allowed {
		return asError("history denied")
	}

	result, err := h.deviceLocationService.GetHistoryByDeviceId(ctx, in)
	if err != nil {
		h.logger.Error("get_device_location_history failed", slog.Any("error", err))
		return asError("failed to get device location history")
	}

	return marshalOut(protocol.GetDeviceLocationHistoryOutType, result)
}

func (h *Handler) openDirectConversation(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.OpenDirectConversationIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid open_direct_conversation data")
	}
	result, err := h.directService.OpenConversation(ctx, userId, in)
	if err != nil {
		h.logger.Error("open_direct_conversation failed", slog.Any("error", err))
		// Map the contact-gate error to its stable code so the client
		// can show the "accept contacts first" flow.
		if errors.Is(err, service.ErrContactsNotAccepted) {
			return asError(service.ErrCodeContactsNotAccepted)
		}
		return asError(err.Error())
	}
	return marshalOut(protocol.OpenDirectConversationOutType, result)
}

func (h *Handler) getDirectConversations(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.GetDirectConversationsIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid get_direct_conversations data")
	}
	result, err := h.directService.ListConversations(ctx, userId, in)
	if err != nil {
		h.logger.Error("get_direct_conversations failed", slog.Any("error", err))
		return asError("failed to list conversations")
	}
	return marshalOut(protocol.GetDirectConversationsOutType, result)
}

func (h *Handler) getDirectMessages(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.GetDirectMessagesIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid get_direct_messages data")
	}
	result, err := h.directService.GetMessages(ctx, userId, in)
	if err != nil {
		h.logger.Error("get_direct_messages failed", slog.Any("error", err))
		return asError(err.Error())
	}
	return marshalOut(protocol.GetDirectMessagesOutType, result)
}

func (h *Handler) sendDirectMessage(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.SendDirectMessageIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid send_direct_message data")
	}
	result, err := h.directService.SendMessage(ctx, userId, in)
	if err != nil {
		h.logger.Error("send_direct_message failed", slog.Any("error", err))
		if errors.Is(err, service.ErrContactsNotAccepted) {
			return asError(service.ErrCodeContactsNotAccepted)
		}
		return asError(err.Error())
	}

	// Fan the canonical server-stamped message to both participants
	// (every device of each).
	out := marshalOut(protocol.SendDirectMessageOutType, protocol.SendDirectMessageOut{Message: result.Message})
	if out != nil {
		hub.SendToUsers([]string{result.AuthorUserId, result.RecipientUserId}, *out)
	}
	return nil
}

func (h *Handler) markDirectRead(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.MarkDirectReadIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid mark_direct_read data")
	}
	result, err := h.directService.MarkRead(ctx, userId, in)
	if err != nil {
		h.logger.Error("mark_direct_read failed", slog.Any("error", err))
		return asError(err.Error())
	}

	if result.MarkedCount > 0 {
		notify := marshalOut(protocol.DirectReadOutType, protocol.DirectReadOut{
			ConversationId: result.ConversationId,
			ReaderUserId:   result.ReaderUserId,
			ReadAt:         result.ReadAt,
		})
		if notify != nil {
			hub.SendToUsers([]string{result.AuthorUserId}, *notify)
		}
	}

	return marshalOut(protocol.MarkDirectReadOutType, protocol.MarkDirectReadOut{
		ConversationId: result.ConversationId,
		ReadAt:         result.ReadAt,
	})
}

func (h *Handler) markGroupRead(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.MarkGroupReadIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid mark_group_read data")
	}
	readAt, err := h.groupService.MarkRead(ctx, userId, in.GroupId)
	if err != nil {
		h.logger.Error("mark_group_read failed", slog.Any("error", err))
		return asError(err.Error())
	}
	return marshalOut(protocol.MarkGroupReadOutType, protocol.MarkGroupReadOut{
		GroupId: in.GroupId,
		ReadAt:  readAt,
	})
}

func (h *Handler) leaveGroup(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.LeaveGroupIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid leave_group data")
	}
	if err := h.groupService.Leave(ctx, userId, in.GroupId); err != nil {
		h.logger.Error("leave_group failed", slog.Any("error", err))
		return asError(err.Error())
	}
	hub.UntrackGroupMembership(userId, in.GroupId)
	return marshalOut(protocol.LeaveGroupOutType, protocol.LeaveGroupOut{GroupId: in.GroupId})
}

func (h *Handler) addContact(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.AddContactIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid add_contact data")
	}
	result, err := h.contactService.AddByUsername(ctx, userId, in.Username)
	if err != nil {
		h.logger.Error("add_contact failed", slog.Any("error", err))
		return asError(err.Error())
	}
	return marshalOut(protocol.AddContactOutType, result)
}

// addContactByUserId sends a contact request using the target's user_id
// directly — required for call sites (group avatar tap, future QR scan)
// that know the userId but have no reliable way to discover the
// username. Response shape matches add_contact so the client can share
// a single handler.
func (h *Handler) addContactByUserId(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.AddContactByUserIdIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid add_contact_by_user_id data")
	}
	result, err := h.contactService.AddByUserId(ctx, userId, in.UserId)
	if err != nil {
		h.logger.Error("add_contact_by_user_id failed", slog.Any("error", err))
		return asError(err.Error())
	}
	return marshalOut(protocol.AddContactOutType, result)
}

func (h *Handler) acceptContactRequest(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.AcceptContactRequestIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid accept_contact_request data")
	}
	result, err := h.contactService.AcceptRequest(ctx, userId, in.ContactUserId)
	if err != nil {
		h.logger.Error("accept_contact_request failed", slog.Any("error", err))
		if errors.Is(err, service.ErrNoPendingRequest) {
			return asError(service.ErrCodeNoPendingRequest)
		}
		return asError(err.Error())
	}
	return marshalOut(protocol.AcceptContactRequestOutType, result)
}

func (h *Handler) declineContactRequest(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.DeclineContactRequestIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid decline_contact_request data")
	}
	if err := h.contactService.DeclineRequest(ctx, userId, in.ContactUserId); err != nil {
		h.logger.Error("decline_contact_request failed", slog.Any("error", err))
		if errors.Is(err, service.ErrNoPendingRequest) {
			return asError(service.ErrCodeNoPendingRequest)
		}
		return asError(err.Error())
	}
	return marshalOut(protocol.DeclineContactRequestOutType, protocol.DeclineContactRequestOut{
		ContactUserId: in.ContactUserId,
	})
}

func (h *Handler) removeContact(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.RemoveContactIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid remove_contact data")
	}
	if err := h.contactService.Remove(ctx, userId, in.ContactUserId); err != nil {
		h.logger.Error("remove_contact failed", slog.Any("error", err))
		return asError(err.Error())
	}
	return marshalOut(protocol.RemoveContactOutType, protocol.RemoveContactOut{ContactUserId: in.ContactUserId})
}

func (h *Handler) getContacts(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.GetContactsIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid get_contacts data")
	}
	result, err := h.contactService.List(ctx, userId, in)
	if err != nil {
		h.logger.Error("get_contacts failed", slog.Any("error", err))
		return asError("failed to list contacts")
	}
	return marshalOut(protocol.GetContactsOutType, result)
}

func (h *Handler) setContactLocationHidden(ctx context.Context, userId string, data json.RawMessage) *protocol.MessageOut {
	var in protocol.SetContactLocationHiddenIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid set_contact_location_hidden data")
	}
	v, err := h.contactService.SetLocationHidden(ctx, userId, in.ContactUserId, in.Hidden)
	if err != nil {
		h.logger.Error("set_contact_location_hidden failed", slog.Any("error", err))
		return asError(err.Error())
	}
	return marshalOut(protocol.SetContactLocationHiddenOutType, protocol.SetContactLocationHiddenOut{Contact: *v})
}

// subscribeDeviceLocation authorises the caller against the target
// device's owner and, on success, registers the caller as a live
// listener so subsequent persist_location frames fan updates back.
// The reply includes the current latest point (or nil) so the client
// can snap its pin without a separate get_latest call.
//
// Auth rules:
//   - Owner always allowed (self-tracking).
//   - Non-owner allowed only when both sides are accepted contacts AND
//     the owner has not hidden their location from the caller.
func (h *Handler) subscribeDeviceLocation(ctx context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.SubscribeDeviceLocationIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid subscribe_device_location data")
	}
	if in.DeviceId == "" {
		return asError("invalid device_id")
	}

	dev, err := h.deviceService.FindById(ctx, in.DeviceId)
	if err != nil {
		h.logger.Error("subscribe_device_location find device failed",
			slog.String("device_id", in.DeviceId), slog.Any("error", err))
		return asError("device not found")
	}
	if dev == nil {
		return asError("device not found")
	}

	allowed, err := h.canViewDeviceOf(ctx, userId, dev.UserId)
	if err != nil {
		h.logger.Error("subscribe_device_location auth check failed",
			slog.Any("error", err))
		return asError("subscribe denied")
	}
	if !allowed {
		return asError("subscribe denied")
	}

	hub.SubscribeDeviceLocation(userId, in.DeviceId)

	latest, err := h.deviceLocationService.GetLatestByDeviceId(ctx, in.DeviceId)
	if err != nil {
		h.logger.Warn("subscribe_device_location latest fetch failed",
			slog.Any("error", err))
		// Non-fatal — subscription is in place; client can wait for
		// the next push or fetch history explicitly.
		latest = nil
	}
	return marshalOut(protocol.SubscribeDeviceLocationOutType,
		protocol.SubscribeDeviceLocationOut{DeviceId: in.DeviceId, Location: latest})
}

// unsubscribeDeviceLocation is unconditional — callers may drop a
// subscription they never held and we just no-op.
func (h *Handler) unsubscribeDeviceLocation(_ context.Context, userId string, data json.RawMessage, hub *Hub) *protocol.MessageOut {
	var in protocol.UnsubscribeDeviceLocationIn
	if err := json.Unmarshal(data, &in); err != nil {
		return asError("invalid unsubscribe_device_location data")
	}
	if in.DeviceId == "" {
		return nil
	}
	hub.UnsubscribeDeviceLocation(userId, in.DeviceId)
	return nil
}

// checkGroupMembership is the hot-path auth gate used by every
// handler that reads/writes group-scoped data on behalf of a connected
// user. Tries the Hub's in-memory online-members cache first; only
// falls through to the DB-backed service check when the cache says
// "no" (which covers the sub-100ms window between WS connect and
// primeGroupMembers goroutine populating the cache, plus the
// genuinely-not-a-member case). On a warm cache this is a single
// `RLock` + map lookup — zero SQL, zero network — which is what lets
// a chat with a noisy location-polling client (every 5s) stop
// drumming on `SELECT COUNT(*) FROM users_groups` for every request.
//
// The service-level CheckMembership still exists for (a) this
// fallback path and (b) service-internal callers (MarkRead, Leave)
// that don't go through the Hub layer.
func (h *Handler) checkGroupMembership(ctx context.Context, hub *Hub, userId string, groupId string) error {
	if hub.IsGroupMember(userId, groupId) {
		return nil
	}
	return h.groupService.CheckMembership(ctx, userId, groupId)
}

// canViewDeviceOf decides whether `viewerUserId` may see live location
// and/or history for devices belonging to `targetUserId`. Three paths:
//  1. Self — always allowed.
//  2. Group-mates — joining a group is explicit opt-in to share location
//     with its members, so this path bypasses the contact-hidden flag
//     (that flag is a per-contact override and doesn't exist for groups).
//  3. Accepted contact who hasn't hidden their location from the viewer.
//
// Returns (allowed, error). Errors bubble out as internal failures; an
// unauthorised-but-no-error result becomes a user-facing "denied".
func (h *Handler) canViewDeviceOf(ctx context.Context, viewerUserId string, targetUserId string) (bool, error) {
	if viewerUserId == targetUserId {
		return true, nil
	}
	// Group path first — cheaper than the two contact queries, and
	// the common case once a user is in any shared group.
	shared, err := h.groupService.SharesAnyGroup(ctx, viewerUserId, targetUserId)
	if err != nil {
		return false, err
	}
	if shared {
		return true, nil
	}
	accepted, err := h.contactService.AreAccepted(ctx, viewerUserId, targetUserId)
	if err != nil {
		return false, err
	}
	if !accepted {
		return false, nil
	}
	hidden, err := h.contactService.IsLocationHidden(ctx, targetUserId, viewerUserId)
	if err != nil {
		return false, err
	}
	return !hidden, nil
}

func marshalOut(msgType protocol.MessageOutType, v interface{}) *protocol.MessageOut {
	data, err := gojson.Marshal(v)
	if err != nil {
		return asError("internal error")
	}
	return &protocol.MessageOut{Type: msgType, Data: data}
}

func asError(msg string) *protocol.MessageOut {
	data, _ := gojson.Marshal(protocol.ErrorOut{Error: msg})
	return &protocol.MessageOut{Type: protocol.ErrorOutType, Data: data}
}
